defmodule HalC2.Aws do
  @moduledoc """
  The MC's AWS connections, Settings → Integrations → AWS beside Slack: the ways this MC
  signs in to AWS (`HalC2.Aws.Cli`), for the `aws.billing` flow node to read billing
  data with. A connection is

      %{"id", "name", "type" => "profile" | "keys" | "assumeRole" | "default",
        "profile", "region", "roleArn", "externalId", "source"}

  kept in `<data>/aws/connections.json` with who it last signed in as (`accountId`,
  `arn`, `verifiedAt`) or why it could not. A `keys` connection's access key lives in the
  secret store (`HalC2.Secrets`, `aws-keys-<id>`) and never reaches a client, which sees
  only `keysSet`.

  Watchers (`subscribe/2`) get `{:hal_c2_aws, node(), status}` on every change, the
  status as `status/0` gives it. Signing in to SSO (`signIn`) runs `aws sso login` with
  a device code in a task; where to confirm the code comes with the status.

  Calls to AWS run in the caller's process, never in this server: `verify/1` and
  `billing/3` read the connections and their keys here and ask AWS themselves.
  """

  use GenServer
  require Logger

  alias HalC2.Aws.{Billing, Cli}

  @types Cli.types()
  @id ~r/^[a-z0-9][a-z0-9-]{0,62}$/
  @fields ~w(name type profile region roleArn externalId source)

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  # --- clients ----------------------------------------------------------------------------

  @doc """
  What clients see: `%{"connections" => [view], "profiles" => [profile], "signIn" => nil |
  %{"connection", "profile", "status" => "starting" | "waiting" | "failed", "url", "code",
  "error"}}`, each view `%{"id", "name", "type", "profile", "region", "roleArn",
  "externalId", "source", "keysSet", "accountId", "arn", "verifiedAt", "error"}`.
  """
  def status do
    GenServer.call(__MODULE__, :status)
  catch
    :exit, _ -> view(%{connections: [], sign_in: nil})
  end

  @doc """
  Sends `pid` `{:hal_c2_aws, node(), status}` on every change until it unsubscribes `ref`
  or exits; answers the status now.
  """
  def subscribe(pid, ref \\ nil), do: GenServer.call(__MODULE__, {:subscribe, pid, ref})

  @doc "Lets go of `pid`'s subscription `ref` only."
  def unsubscribe(pid, ref \\ nil), do: GenServer.cast(__MODULE__, {:unsubscribe, pid, ref})

  @doc """
  `integrations.aws.*` RPCs: `status`; `save {connection}` (adds one, or changes the one
  with its id); `remove {id}`; `saveKeys {id, accessKeyId, secretAccessKey, sessionToken?}`;
  `forgetKeys {id}`; `verify {id}` (who it signs in as, `{accountId, arn}`); `signIn {id}`
  (an SSO profile's device-code sign-in, followed in the status).
  """
  def handle("status", _input), do: {:ok, status()}

  def handle("save", %{"connection" => %{} = connection}),
    do: GenServer.call(__MODULE__, {:save, connection})

  def handle("remove", %{"id" => id}) when is_binary(id),
    do: GenServer.call(__MODULE__, {:remove, id})

  def handle(
        "saveKeys",
        %{"id" => id, "accessKeyId" => key, "secretAccessKey" => secret} = input
      )
      when is_binary(id) and is_binary(key) and is_binary(secret) do
    key = String.trim(key)
    secret = String.trim(secret)

    if Regex.match?(~r/^[A-Z0-9]{16,128}$/, key) and secret != "" do
      stored = %{"accessKeyId" => key, "secretAccessKey" => secret}

      stored =
        case String.trim(input["sessionToken"] || "") do
          "" -> stored
          token -> Map.put(stored, "sessionToken", token)
        end

      GenServer.call(__MODULE__, {:save_keys, id, stored})
    else
      {:error, "That is not an AWS access key ID and secret."}
    end
  end

  def handle("forgetKeys", %{"id" => id}) when is_binary(id),
    do: GenServer.call(__MODULE__, {:forget_keys, id})

  def handle("verify", %{"id" => id}) when is_binary(id), do: verify(id)

  def handle("signIn", %{"id" => id}) when is_binary(id),
    do: GenServer.call(__MODULE__, {:sign_in, id})

  def handle(method, _input)
      when method in ~w(save remove saveKeys forgetKeys verify signIn),
      do: {:error, "integrations.aws.#{method} is missing what it needs."}

  def handle(method, _input), do: {:error, "unknown method integrations.aws.#{method}"}

  # --- the MC -----------------------------------------------------------------------------

  @doc "The connections by id, as kept (no keys)."
  def connections do
    GenServer.call(__MODULE__, :connections)
  catch
    :exit, _ -> %{}
  end

  @doc "A connection's display name, or its id when it has none or is gone."
  def name(id), do: Cli.name(connections()[id] || %{"id" => id})

  @doc """
  Who connection `id` signs in as: `{:ok, %{"accountId", "arn"}}` or `{:error, why}`, kept
  with the connection either way.
  """
  def verify(id, run \\ cli()) do
    {connections, keys} = resolve()

    case connections[id] do
      nil ->
        {:error, "#{id} is not an AWS connection on this MC."}

      connection ->
        result =
          with {:ok, env} <- Cli.env(connection, connections, keys, run),
               {:ok, identity} <- Cli.identity(env, run) do
            {:ok, %{"accountId" => identity["Account"], "arn" => identity["Arn"]}}
          else
            {:error, message} -> {:error, Cli.explain(message, connection)}
          end

        GenServer.cast(__MODULE__, {:verified, id, result})
        result
    end
  end

  @doc """
  The `aws.billing` node's requests, answered with the connections' credentials
  (`HalC2.Aws.Billing.answer/5`); `allowed?.(connection, op)` is the node's grant. Who
  each connection signed in as is kept with it.
  """
  def billing(requests, allowed?, run \\ cli()) when is_list(requests) do
    {connections, keys} = resolve()
    result = Billing.answer(requests, connections, keys, run, allowed?)

    for {id, identity} <- result["identities"] do
      verified = if identity["error"], do: {:error, identity["error"]}, else: {:ok, identity}
      GenServer.cast(__MODULE__, {:verified, id, verified})
    end

    result
  end

  # The CLI, or the fake `:aws_cli` names in tests.
  defp cli, do: Application.get_env(:hal_c2, :aws_cli, &Cli.cli/2)

  # The connections, and the access keys of those that sign in with keys. A request that
  # names no connection here is answered so by `Billing.answer/5`.
  defp resolve do
    connections = GenServer.call(__MODULE__, :connections)

    keys =
      for {id, %{"type" => "keys"}} <- connections,
          stored = read_keys(id),
          into: %{},
          do: {id, stored}

    {connections, keys}
  end

  # --- server -----------------------------------------------------------------------------

  @impl true
  def init(nil) do
    {:ok, tasks} = Task.Supervisor.start_link()

    {:ok,
     %{
       connections: load(),
       sign_in: nil,
       job: nil,
       tasks: tasks,
       watchers: %{},
       seen: nil
     }}
  end

  @impl true
  def handle_call(:status, _from, state), do: {:reply, view(state), state}

  def handle_call(:connections, _from, state),
    do: {:reply, Map.new(state.connections, &{&1["id"], kept(&1)}), state}

  def handle_call({:subscribe, pid, ref}, _from, state) do
    watchers = HalC2.Watchers.add(state.watchers, pid, ref)
    view = view(state)
    {:reply, {:ok, view}, %{state | watchers: watchers, seen: view}}
  end

  def handle_call({:save, input}, _from, state) do
    case check(input, state.connections) do
      {:ok, connection} ->
        previous = Enum.find(state.connections, &(&1["id"] == connection["id"]))

        # A change to how it signs in forgets who it signed in as, and keys it no longer uses.
        connection =
          if previous && Map.take(previous, @fields) == Map.take(connection, @fields),
            do: Map.merge(previous, connection),
            else: connection

        if previous != nil and previous["type"] == "keys" and connection["type"] != "keys",
          do: HalC2.Secrets.delete(secret(connection["id"]))

        connections =
          if previous,
            do:
              Enum.map(
                state.connections,
                &if(&1["id"] == connection["id"], do: connection, else: &1)
              ),
            else: state.connections ++ [connection]

        state = store(%{state | connections: connections})
        {:reply, {:ok, %{"id" => connection["id"], "status" => view(state)}}, publish(state)}

      {:error, _} = error ->
        {:reply, error, state}
    end
  end

  def handle_call({:remove, id}, _from, state) do
    users = Enum.filter(state.connections, &(&1["type"] == "assumeRole" and &1["source"] == id))

    cond do
      not Enum.any?(state.connections, &(&1["id"] == id)) ->
        {:reply, {:error, "#{id} is not an AWS connection on this MC."}, state}

      users != [] ->
        {:reply,
         {:error,
          "#{Enum.map_join(users, ", ", &Cli.name/1)} takes on its role with #{id}; change that first."},
         state}

      true ->
        HalC2.Secrets.delete(secret(id))
        state = store(%{state | connections: Enum.reject(state.connections, &(&1["id"] == id))})
        {:reply, {:ok, view(state)}, publish(state)}
    end
  end

  def handle_call({:save_keys, id, stored}, _from, state) do
    case Enum.find(state.connections, &(&1["id"] == id)) do
      %{"type" => "keys"} ->
        HalC2.Secrets.put(secret(id), JSON.encode!(stored))
        # The cleared check is kept too, or a restart brings the old error back.
        state = update(state, id, &Map.drop(&1, ~w(accountId arn verifiedAt error))) |> store()
        {:reply, {:ok, view(state)}, publish(state)}

      nil ->
        {:reply, {:error, "#{id} is not an AWS connection on this MC."}, state}

      _ ->
        {:reply, {:error, "#{id} does not sign in with access keys."}, state}
    end
  end

  def handle_call({:forget_keys, id}, _from, state) do
    case Enum.find(state.connections, &(&1["id"] == id)) do
      %{"type" => "keys"} ->
        HalC2.Secrets.delete(secret(id))
        # The cleared check is kept too, or a restart brings the old error back.
        state = update(state, id, &Map.drop(&1, ~w(accountId arn verifiedAt error))) |> store()
        {:reply, {:ok, view(state)}, publish(state)}

      nil ->
        {:reply, {:error, "#{id} is not an AWS connection on this MC."}, state}

      _ ->
        {:reply, {:error, "#{id} does not sign in with access keys."}, state}
    end
  end

  def handle_call({:sign_in, id}, _from, state) do
    connection = Enum.find(state.connections, &(&1["id"] == id))
    profile = connection && connection["type"] == "profile" && connection["profile"]

    if profile && Enum.any?(Cli.profiles(), &(&1["name"] == profile and &1["sso"])) do
      if state.job, do: Process.exit(state.job.pid, :kill)
      server = self()
      gen = make_ref()

      told = fn url, code -> send(server, {:sign_in_heard, gen, url, code}) end
      sso_login = Application.get_env(:hal_c2, :aws_sso_login, &Cli.sso_login/2)

      %Task{pid: pid, ref: ref} =
        Task.Supervisor.async_nolink(state.tasks, fn -> sso_login.(profile, told) end)

      sign_in = %{
        "connection" => id,
        "profile" => profile,
        "status" => "starting",
        "url" => nil,
        "code" => nil,
        "error" => nil
      }

      state = %{state | sign_in: sign_in, job: %{pid: pid, ref: ref, gen: gen, id: id}}
      {:reply, {:ok, sign_in}, publish(state)}
    else
      {:reply, {:error, "#{id} does not sign in with an SSO profile in this MC's AWS config."},
       state}
    end
  end

  @impl true
  def handle_cast({:unsubscribe, pid, ref}, state),
    do: {:noreply, %{state | watchers: HalC2.Watchers.remove(state.watchers, pid, ref)}}

  def handle_cast({:verified, id, result}, state) do
    state =
      update(state, id, fn connection ->
        case result do
          {:ok, identity} ->
            connection
            |> Map.drop(["error"])
            |> Map.merge(%{
              "accountId" => identity["accountId"],
              "arn" => identity["arn"],
              "verifiedAt" =>
                DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()
            })

          {:error, why} ->
            Map.put(connection, "error", why)
        end
      end)

    {:noreply, state |> store() |> publish()}
  end

  @impl true
  def handle_info({:sign_in_heard, gen, url, code}, %{job: %{gen: gen}} = state) do
    sign_in = %{state.sign_in | "status" => "waiting", "url" => url, "code" => code}
    {:noreply, publish(%{state | sign_in: sign_in})}
  end

  def handle_info({:sign_in_heard, _gen, _url, _code}, state), do: {:noreply, state}

  def handle_info({ref, result}, %{job: %{ref: ref, id: id}} = state) do
    Process.demonitor(ref, [:flush])
    state = %{state | job: nil}

    case result do
      :ok ->
        # Signed in: who it is now is worth asking at once, off this server.
        Task.Supervisor.start_child(state.tasks, fn -> verify(id) end)
        {:noreply, publish(%{state | sign_in: nil})}

      {:error, why} ->
        sign_in = %{state.sign_in | "status" => "failed", "error" => why}
        {:noreply, publish(%{state | sign_in: sign_in})}
    end
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{job: %{ref: ref}} = state) do
    error = if reason == :killed, do: nil, else: "The SSO sign-in stopped: #{inspect(reason)}"

    sign_in =
      if error && state.sign_in,
        do: %{state.sign_in | "status" => "failed", "error" => error},
        else: nil

    {:noreply, publish(%{state | job: nil, sign_in: sign_in})}
  end

  def handle_info({:DOWN, ref, :process, pid, _}, state),
    do: {:noreply, %{state | watchers: HalC2.Watchers.down(state.watchers, ref, pid)}}

  def handle_info(_message, state), do: {:noreply, state}

  # --- connections ------------------------------------------------------------------------

  # A connection as saved: its fields trimmed, an id made from its name when it has none.
  defp check(input, connections) do
    connection =
      for key <- @fields, value = present(input[key]), into: %{}, do: {key, value}

    id =
      case present(input["id"]) do
        nil -> fresh_id(connection["name"] || "aws", connections)
        id -> id
      end

    connection = Map.put(connection, "id", id)
    others = Enum.reject(connections, &(&1["id"] == id))
    by_id = Map.new(others, &{&1["id"], &1}) |> Map.put(id, connection)
    name = Cli.name(connection)

    cond do
      not Regex.match?(@id, id) ->
        {:error, "A connection's id is lowercase letters, digits and dashes."}

      connection["name"] == nil ->
        {:error, "Give the connection a name."}

      connection["type"] not in @types ->
        {:error, "#{name}: sign in with one of #{Enum.join(@types, ", ")}."}

      connection["type"] == "profile" and connection["profile"] == nil ->
        {:error, "#{name}: name the profile it signs in with."}

      connection["type"] == "assumeRole" and Cli.account(connection["roleArn"]) == nil ->
        {:error, "#{name}: give the ARN of the role it takes on."}

      connection["type"] == "assumeRole" and
          (connection["source"] == id or not Map.has_key?(by_id, connection["source"])) ->
        {:error, "#{name}: pick another connection to take the role on with."}

      connection["type"] == "assumeRole" and loops?(id, by_id) ->
        {:error, "#{name} takes on a role through itself."}

      true ->
        {:ok, connection}
    end
  end

  defp loops?(id, by_id, seen \\ []) do
    case by_id[id] do
      %{"type" => "assumeRole", "source" => source} ->
        source in seen or source == id or length(seen) > 4 or loops?(source, by_id, [id | seen])

      _ ->
        false
    end
  end

  defp fresh_id(name, connections) do
    base =
      name
      |> String.downcase()
      |> String.replace(~r/[^a-z0-9]+/, "-")
      |> String.trim("-")
      |> String.slice(0, 50)
      |> case do
        "" -> "aws"
        slug -> slug
      end

    taken = MapSet.new(connections, & &1["id"])

    Stream.iterate(1, &(&1 + 1))
    |> Stream.map(&if(&1 == 1, do: base, else: "#{base}-#{&1}"))
    |> Enum.find(&(not MapSet.member?(taken, &1)))
  end

  defp update(state, id, fun),
    do: %{
      state
      | connections: Enum.map(state.connections, &if(&1["id"] == id, do: fun.(&1), else: &1))
    }

  # A connection as the MC uses it: how it signs in, no record of when.
  defp kept(connection), do: Map.take(connection, ["id" | @fields])

  defp view(state) do
    %{
      "connections" =>
        for connection <- state.connections do
          Map.merge(
            Map.new(
              ["id" | @fields] ++ ~w(accountId arn verifiedAt error),
              &{&1, connection[&1]}
            ),
            %{"keysSet" => connection["type"] == "keys" and read_keys(connection["id"]) != nil}
          )
        end,
      "profiles" => Cli.profiles(),
      "signIn" => state.sign_in
    }
  end

  defp publish(state) do
    view = view(state)

    if view != state.seen,
      do: HalC2.Watchers.notify(state.watchers, {:hal_c2_aws, node(), view})

    %{state | seen: view}
  end

  defp secret(id), do: "aws-keys-" <> id

  defp read_keys(id) do
    with bytes when is_binary(bytes) <- HalC2.Secrets.get(secret(id)),
         {:ok, %{"accessKeyId" => _, "secretAccessKey" => _} = stored} <- JSON.decode(bytes) do
      stored
    else
      _ -> nil
    end
  end

  defp file, do: Path.join([HalC2.Paths.data_dir(), "aws", "connections.json"])

  # Reads only `file/0`, the fixed connections file in the MC's data directory.
  # sobelow_skip ["Traversal.FileModule"]
  defp load do
    with {:ok, bytes} <- File.read(file()),
         {:ok, %{"connections" => connections}} when is_list(connections) <- JSON.decode(bytes) do
      Enum.filter(connections, &(is_map(&1) and is_binary(&1["id"])))
    else
      {:error, :enoent} ->
        []

      other ->
        Logger.warning("The AWS connections could not be read: #{inspect(other)}")
        []
    end
  end

  # Writes only `file/0` and a uniquely named temporary file beside it.
  # sobelow_skip ["Traversal.FileModule"]
  defp store(state) do
    path = file()
    File.mkdir_p!(Path.dirname(path))
    tmp = path <> ".#{System.unique_integer([:positive])}.tmp"
    File.write!(tmp, JSON.encode!(%{"connections" => state.connections}))
    File.rename!(tmp, path)
    state
  end

  defp present(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp present(_value), do: nil
end

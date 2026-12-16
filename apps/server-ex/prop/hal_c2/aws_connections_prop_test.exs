defmodule HalC2.AwsConnectionsPropTest do
  @moduledoc """
  `HalC2.Aws`, the MC's AWS connections, against a model of what it promises, with the
  fake `aws` of `HalC2.Test.FakeAws`.

  Commands save a connection (the MC's own credentials, a profile, access keys, or a role
  taken on with another connection, which may be refused as unknown, itself or a loop),
  change one to sign in another way, remove one (refused while a role uses it), save and
  forget access keys, check who a connection is and restart the service. After every step
  the status must match the model: which connections there are and how each signs in,
  whether its keys are set, the account it last signed in as and whether its last check
  failed. The secret store holds a connection's keys exactly when the model does, and
  neither the status nor the connections file ever carries them.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.Aws
  alias HalC2.Test.FakeAws

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  @ids ~w(a b c)
  @types ~w(default profile keys assumeRole)
  @key "AKIAIOSFODNN7EXAMPLE"
  @secret "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY"
  @role_arn "arn:aws:iam::222222222222:role/billing"

  property "AWS connections are saved, changed, checked and removed as the model says",
    numtests: HalC2.Prop.numtests(100),
    max_size: 30 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            start()
            {history, state, result} = run_commands(__MODULE__, cmds)
            HalC2.Prop.stop_services()

            (result == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  defp start do
    home = HalC2.Prop.scratch_home("aws")
    HalC2.Prop.put_system_env("AWS_CONFIG_FILE", Path.join(home, "aws-config"))
    HalC2.Prop.put_system_env("AWS_SHARED_CREDENTIALS_FILE", Path.join(home, "aws-credentials"))
    # The fake tells whoever runs it about each call; nobody here listens.
    HalC2.Prop.put_env(:aws_cli, FakeAws.cli(spawn(fn -> :ok end)))
    HalC2.Prop.start_services([Aws])
  end

  # --- the real thing ---------------------------------------------------------------------

  def save(id, type, source) do
    connection =
      case type do
        "profile" -> %{"profile" => "p"}
        "assumeRole" -> %{"roleArn" => @role_arn, "source" => source}
        _ -> %{}
      end

    observe(
      Aws.handle("save", %{
        "connection" => Map.merge(connection, %{"id" => id, "name" => id, "type" => type})
      })
    )
  end

  def remove(id), do: observe(Aws.handle("remove", %{"id" => id}))

  def save_keys(id),
    do:
      observe(
        Aws.handle("saveKeys", %{"id" => id, "accessKeyId" => @key, "secretAccessKey" => @secret})
      )

  def forget_keys(id), do: observe(Aws.handle("forgetKeys", %{"id" => id}))
  def verify(id), do: observe(Aws.handle("verify", %{"id" => id}))

  def restart do
    HalC2.Prop.restart_service(Aws)
    observe({:ok, nil})
  end

  # What the step answered, what the status says now, and what is kept on disk.
  defp observe(reply) do
    status = Aws.status()
    file = Path.join([HalC2.Paths.data_dir(), "aws", "connections.json"])

    %{
      ok: match?({:ok, _}, reply),
      connections:
        Map.new(status["connections"], fn c ->
          {c["id"],
           %{
             type: c["type"],
             source: c["source"],
             keys: c["keysSet"],
             account: c["accountId"],
             failed: c["error"] != nil
           }}
        end),
      secrets:
        for(
          id <- @ids,
          File.exists?(Path.join([HalC2.Paths.data_dir(), "secrets", "aws-keys-#{id}.bin"])),
          into: MapSet.new(),
          do: id
        ),
      leaked:
        Enum.any?([inspect(reply), inspect(status), File.read(file) |> inspect()], fn text ->
          text =~ @key or text =~ @secret
        end)
    }
  end

  # --- model ------------------------------------------------------------------------------

  # id => %{type, source, keys, account, failed}
  def initial_state, do: %{}

  def command(state) do
    frequency([
      {5, {:call, __MODULE__, :save, [id(), elements(@types), id()]}},
      {2, {:call, __MODULE__, :remove, [id()]}},
      {3, {:call, __MODULE__, :save_keys, [id()]}},
      {1, {:call, __MODULE__, :forget_keys, [id()]}},
      {4, {:call, __MODULE__, :verify, [id()]}},
      {1, {:call, __MODULE__, :restart, []}}
    ])
    |> then(fn gen ->
      if state == %{}, do: {:call, __MODULE__, :save, [id(), elements(@types), id()]}, else: gen
    end)
  end

  defp id, do: elements(@ids)

  def precondition(_state, _call), do: true

  def next_state(state, _result, call), do: state |> step(call) |> elem(1)

  def postcondition(state, call, result) do
    {ok, after_} = step(state, call)

    keys = for {id, %{keys: true}} <- after_, into: MapSet.new(), do: id

    result.ok == ok and result.connections == after_ and result.secrets == keys and
      not result.leaked
  end

  # The step in the model: whether the MC answers it without an error, and the state after.
  defp step(state, {:call, _, :save, [id, type, source]}) do
    source = if type == "assumeRole", do: source
    connection = %{type: type, source: source, keys: false, account: nil, failed: false}
    after_ = Map.put(state, id, connection)

    cond do
      type == "assumeRole" and
          (source == id or not Map.has_key?(state, source) or loops?(after_, id, [])) ->
        {false, state}

      (previous = state[id]) && previous.type == type && previous.source == source ->
        {true, state}

      true ->
        {true, after_}
    end
  end

  defp step(state, {:call, _, :remove, [id]}) do
    if Map.has_key?(state, id) and not Enum.any?(state, fn {_, c} -> c.source == id end),
      do: {true, Map.delete(state, id)},
      else: {false, state}
  end

  defp step(state, {:call, _, :save_keys, [id]}) do
    case state[id] do
      %{type: "keys"} = c ->
        {true, Map.put(state, id, %{c | keys: true, account: nil, failed: false})}

      _ ->
        {false, state}
    end
  end

  defp step(state, {:call, _, :forget_keys, [id]}) do
    case state[id] do
      %{type: "keys"} = c ->
        {true, Map.put(state, id, %{c | keys: false, account: nil, failed: false})}

      _ ->
        {false, state}
    end
  end

  defp step(state, {:call, _, :verify, [id]}) do
    case state[id] do
      nil ->
        {false, state}

      c ->
        case account(state, id) do
          nil -> {false, Map.put(state, id, %{c | failed: true})}
          account -> {true, Map.put(state, id, %{c | account: account, failed: false})}
        end
    end
  end

  defp step(state, {:call, _, :restart, []}), do: {true, state}

  # Who `id` signs in as with the fake CLI, or nil when it cannot sign in. A role answers
  # as the role's account, whoever took it on.
  defp account(state, id) do
    case state[id] do
      %{type: type} when type in ~w(default profile) -> FakeAws.account()
      %{type: "keys", keys: true} -> FakeAws.account()
      %{type: "keys"} -> nil
      %{type: "assumeRole", source: source} -> if account(state, source), do: "222222222222"
    end
  end

  defp loops?(state, id, seen) do
    case state[id] do
      %{type: "assumeRole", source: source} ->
        source in [id | seen] or loops?(state, source, [id | seen])

      _ ->
        false
    end
  end
end

defmodule HalC2.OpenShell.Client do
  @moduledoc """
  The MC's side of OpenShell's `openshell.v1.OpenShell` gRPC API, over HTTP/2 with
  mutual TLS. This is the whole surface the MC uses; it holds no API for provider
  policy approvals or operator work, never reads a provider's credentials back
  (`create_provider/4` only writes them), and refuses a plaintext endpoint.

      {:ok, conn} = Client.connect()
      {:ok, %{version: "0.1.7"}} = Client.health(conn)
      {:ok, sandbox} = Client.create_sandbox(conn, "review-42", labels: %{"halc2.github.io/review" => "42"},
        image: image, policy: policy, limits: %{cpu: "2", memory: "4Gi"})
      :ok = Client.write_file(conn, "review-42", "/sandbox/review.bundle", {:file, bundle})
      {:ok, exec} = Client.exec(conn, "review-42", ["claude", "--print"])
      # {:openshell_exec, ^exec, {:stdout, data}} ... {:openshell_exec, ^exec, {:exit, 0}}
      {:ok, sandboxes} = Client.list_sandboxes(conn, %{"halc2.github.io/review" => "42"})
      :ok = Client.delete_sandbox(conn, "review-42")
      Client.disconnect(conn)

  Every request is scoped to the `hal-c2` workspace (`HalC2.OpenShell.workspace/0`).
  On OpenShell 0.1.7 that scope is advisory: without an OIDC provider the gateway
  treats every certificate it accepts as a platform admin, so the MC enforces
  ownership itself. Every sandbox it creates carries this MC's owner label
  (`HalC2.OpenShell.owner_label/0`), listing returns only those, and deleting one
  that lacks it is refused.

  A gateway belongs to one environment. `connect/0` refuses one that holds another
  environment's sandboxes (`other_environments/2`), since under that same lack of
  scoping the two would see each other's; it never touches theirs.

  Each call is bounded (10 s by default, longer for those that wait on the gateway's
  work or its mutation lock, `:timeout` to change it); an exec runs until it exits or
  is cancelled (`HalC2.OpenShell.Exec`).
  """

  alias HalC2.OpenShell
  alias HalC2.OpenShell.Exec
  alias HalC2.OpenShell.Proto.Openshell.Datamodel.V1, as: Datamodel
  alias HalC2.OpenShell.Proto.Openshell.Datamodel.V1.WorkspaceSelector
  alias HalC2.OpenShell.Proto.Openshell.V1, as: Pb
  alias Pb.OpenShell.Stub

  # `dial` opens another connection to the same gateway, for an exec stream.
  @enforce_keys [:channel, :dial]
  defstruct [:channel, :dial]

  @type t :: %__MODULE__{channel: GRPC.Channel.t(), dial: {String.t(), keyword()}}
  @timeout 10_000
  # CreateSandbox answers once the driver has pulled the sandbox's images, and
  # DeleteSandbox once the container stopped, which on Podman may take its whole
  # 45 s stop timeout (OpenShell 0.1.7); both get longer than other calls by default.
  @create_timeout 300_000
  @delete_call_timeout 90_000
  # The gateway serialises mutations behind a workspace lock it waits 10 s for, so a
  # profile import or provider create bounded as other calls are runs out of time
  # whenever another mutation holds it (#1900).
  @setup_timeout 60_000
  @max_name 19
  # A label value the gateway accepts: what Kubernetes allows.
  @label_key ~r/\A([a-z0-9]([-a-z0-9]*[a-z0-9])?(\.[a-z0-9]([-a-z0-9]*[a-z0-9])?)*\/)?[A-Za-z0-9]([-A-Za-z0-9_.]{0,61}[A-Za-z0-9])?\z/
  @label_value ~r/\A([A-Za-z0-9]([-A-Za-z0-9_.]{0,61}[A-Za-z0-9])?)?\z/

  @doc """
  Connects to the installed gateway (`HalC2.OpenShell.endpoint/0`) to use it:
  `{:error, {:shared_gateway, environments}}` when another HAL-C2 environment has
  sandboxes on it, so no new sandbox is made there. Checked on every connect, since
  a gateway can become shared after it was set up. Managing a gateway that is
  shared (status, draining, uninstalling) uses `connect_unchecked/0`.
  """
  def connect do
    with {:ok, conn} <- connect_unchecked() do
      case alone(conn) do
        :ok ->
          {:ok, conn}

        error ->
          disconnect(conn)
          error
      end
    end
  end

  defp alone(conn, opts \\ []) do
    case other_environments(conn, opts) do
      {:ok, []} -> :ok
      {:ok, others} -> {:error, {:shared_gateway, others}}
      error -> error
    end
  end

  @doc "Connects to the installed gateway without checking who else uses it."
  def connect_unchecked do
    with {:ok, endpoint, credentials} <- OpenShell.endpoint(), do: connect(endpoint, credentials)
  end

  @doc """
  Connects to `endpoint` (`https://host:port`) with `ca:`, `cert:` and `key:` file
  paths.
  """

  def connect(endpoint, credentials) do
    with {:ok, host, port} <- parse_endpoint(endpoint),
         {:ok, ssl} <- ssl_options(host, credentials) do
      dial =
        {"#{address_family(host)}:#{host}:#{port}",
         [cred: GRPC.Credential.new(ssl: ssl), adapter: GRPC.Client.Adapters.Mint]}

      with {:ok, channel} <- dial(dial), do: {:ok, %__MODULE__{channel: channel, dial: dial}}
    end
  end

  defp dial({target, opts}) do
    case GRPC.Stub.connect(target, opts) do
      {:ok, channel} -> {:ok, channel}
      {:error, reason} -> {:error, {:connect, reason}}
    end
  end

  @doc false
  def parse_endpoint(endpoint) do
    case URI.parse(endpoint) do
      %URI{scheme: "https", host: host, port: port, path: path}
      when is_binary(host) and host != "" and is_integer(port) and path in [nil, "", "/"] ->
        {:ok, host, port}

      %URI{scheme: scheme} when scheme in ["http", "h2c", "grpc"] ->
        {:error, :plaintext_refused}

      _ ->
        {:error, :bad_endpoint}
    end
  end

  defp address_family(host) do
    case :inet.parse_address(to_charlist(host)) do
      {:ok, {_, _, _, _, _, _, _, _}} -> "ipv6"
      _ -> "ipv4"
    end
  end

  # `anonymous: true` presents no certificate: how `HalC2.OpenShell.Install.smoke/2`
  # checks that the gateway refuses a caller that has none.
  #
  # The files are read here and handed to ssl as DER, not as paths: ssl caches a
  # PEM file by its path, so after `rotate` replaced the certificates in place a
  # path would keep verifying with the old CA for minutes.
  defp ssl_options(host, credentials) do
    keys = if credentials[:anonymous], do: [:ca], else: [:ca, :cert, :key]

    with {:ok, pems} <- read_pems(credentials, keys),
         [_ | _] = cas <- for({:Certificate, der, _} <- pems[:ca], do: der),
         {:ok, identity} <- identity(pems) do
      {:ok,
       [
         verify: :verify_peer,
         cacerts: cas,
         versions: [:"tlsv1.3", :"tlsv1.2"],
         server_name_indication:
           if(match?({:ok, _}, :inet.parse_address(to_charlist(host))),
             do: :disable,
             else: to_charlist(host)
           )
       ] ++ identity}
    else
      _ -> {:error, :credentials_missing}
    end
  end

  # The MC's own pki directory, or the files the local user passed to `reuse`.
  # sobelow_skip ["Traversal.FileModule"]
  defp read_pems(credentials, keys) do
    Enum.reduce_while(keys, {:ok, %{}}, fn key, {:ok, acc} ->
      with path when is_binary(path) <- Keyword.get(credentials, key),
           {:ok, text} <- File.read(path),
           [_ | _] = entries <- :public_key.pem_decode(text) do
        {:cont, {:ok, Map.put(acc, key, entries)}}
      else
        _ -> {:halt, :error}
      end
    end)
  end

  defp identity(%{cert: certs, key: keys}) do
    chain = for {:Certificate, der, :not_encrypted} <- certs, do: der

    key =
      Enum.find_value(keys, fn
        {type, der, :not_encrypted}
        when type in [:ECPrivateKey, :RSAPrivateKey, :PrivateKeyInfo] ->
          {type, der}

        _ ->
          nil
      end)

    if chain != [] and key, do: {:ok, [cert: chain, key: key]}, else: :error
  end

  defp identity(_anonymous), do: {:ok, []}

  @doc "Closes the connection. An exec stream has its own, and ends on its own terms."
  def disconnect(%__MODULE__{channel: channel}) do
    GRPC.Stub.disconnect(channel)
    :ok
  end

  @doc """
  `{:ok, %{status: :healthy | :degraded | :unhealthy | :unspecified, version}}`.
  The one call the gateway answers without authenticating the caller.
  """
  def health(%__MODULE__{} = conn, opts \\ []) do
    with {:ok, %Pb.HealthResponse{status: status, version: version}} <-
           call(conn, :health, %Pb.HealthRequest{}, opts) do
      {:ok, %{status: service_status(status), version: version}}
    end
  end

  @doc "Who the gateway takes this MC's certificate for: `%{subject, roles, identity_provider}`."
  def current_user(%__MODULE__{} = conn, opts \\ []) do
    with {:ok, %Pb.GetCurrentUserResponse{} = user} <-
           call(conn, :get_current_user, %Pb.GetCurrentUserRequest{}, opts) do
      {:ok,
       %{subject: user.subject, roles: user.roles, identity_provider: user.identity_provider}}
    end
  end

  @doc "`{:ok, %{version, drivers}}`: the gateway's version and its compute drivers."
  def gateway_info(%__MODULE__{} = conn, opts \\ []) do
    with {:ok, %Pb.GetGatewayInfoResponse{} = info} <-
           call(conn, :get_gateway_info, %Pb.GetGatewayInfoRequest{}, opts) do
      {:ok,
       %{
         version: info.gateway_version,
         drivers: Enum.map(info.compute_drivers, &Map.get(&1, :name))
       }}
    end
  end

  @doc "Creates the `hal-c2` workspace unless it exists."
  def ensure_workspace(%__MODULE__{} = conn, opts \\ []) do
    name = OpenShell.workspace()

    case call(conn, :get_workspace, %Pb.GetWorkspaceRequest{name: name}, opts) do
      {:ok, _} ->
        :ok

      {:error, %{status: :not_found}} ->
        case call(conn, :create_workspace, %Pb.CreateWorkspaceRequest{name: name}, opts) do
          {:ok, _} -> :ok
          {:error, %{status: :already_exists}} -> :ok
          error -> error
        end

      error ->
        error
    end
  end

  @doc "The longest sandbox name OpenShell 0.1.7 takes."
  def max_name, do: @max_name

  @doc """
  Creates sandbox `name` and returns it (`sandbox/1`). Options:

    * `:labels` - a map; this MC's owner label is added and cannot be replaced
    * `:image` - the workload image, by digest (the manifest's default otherwise)
    * `:policy` - an `openshell.sandbox.v1.SandboxPolicy` struct
    * `:limits` - `%{cpu: "2", memory: "4Gi"}`; the PID ceiling is the gateway's
      (`HalC2.OpenShell.Config.pids_limit/0`)
    * `:environment` - a map of variables
    * `:command` - the main process, a list (the image's otherwise)
    * `:providers` - provider names to attach
    * `:timeout` - ms to wait for the answer (#{@create_timeout}: it comes once the
      images are pulled)

  `name` is at most `max_name/0` characters. `{:error, {:shared_gateway,
  environments}}`, and nothing made, once the gateway holds another HAL-C2
  environment's sandboxes, even on a connection made before they came.
  """
  def create_sandbox(%__MODULE__{} = conn, name, opts \\ []) do
    with {:ok, labels} <- owned_labels(Keyword.get(opts, :labels, %{})),
         :ok <- alone(conn, opts) do
      template = %Pb.SandboxTemplate{
        image: Keyword.get(opts, :image, ""),
        resources: resources(Keyword.get(opts, :limits)),
        driver_config: driver_config(Keyword.get(opts, :driver_config))
      }

      spec = %Pb.SandboxSpec{
        template: template,
        policy: Keyword.get(opts, :policy),
        environment: Map.new(Keyword.get(opts, :environment, %{})),
        command: Keyword.get(opts, :command, []),
        providers: Keyword.get(opts, :providers, []),
        restart_policy: :SANDBOX_RESTART_POLICY_NEVER
      }

      request = %Pb.CreateSandboxRequest{
        workspace_scope: scope(),
        name: name,
        labels: labels,
        spec: spec
      }

      with {:ok, %Pb.SandboxResponse{sandbox: sandbox}} <-
             call(
               conn,
               :create_sandbox,
               request,
               Keyword.put_new(opts, :timeout, @create_timeout)
             ) do
        {:ok, sandbox(sandbox)}
      end
    end
  end

  # `%{driver => config}`: the gateway hands its driver's block to the driver and
  # ignores the rest.
  defp driver_config(nil), do: nil
  defp driver_config(config), do: Google.Protobuf.from_map(config)

  defp resources(nil), do: nil

  # Limits only: OpenShell's Docker driver refuses requests (FAILED_PRECONDITION). The
  # gateway hands `limits` to its driver as cgroup CPU and memory limits, which a
  # runtime without the controllers drops, so a caller that needs them reads them back.
  defp resources(limits) do
    limits = for {k, v} when k in [:cpu, :memory] <- limits, into: %{}, do: {to_string(k), v}
    Google.Protobuf.from_map(%{"limits" => limits})
  end

  @doc "`{:ok, sandbox}` (`sandbox/1`), `{:error, :not_owned}` or the gateway's error."
  def get_sandbox(%__MODULE__{} = conn, name, opts \\ []) do
    request = %Pb.GetSandboxRequest{workspace_scope: scope(), name: name}

    with {:ok, %Pb.SandboxResponse{sandbox: sandbox}} <- call(conn, :get_sandbox, request, opts) do
      sandbox = sandbox(sandbox)
      if owned?(sandbox), do: {:ok, sandbox}, else: {:error, :not_owned}
    end
  end

  @doc "This MC's sandboxes that carry every label in `labels`, all pages of them."
  def list_sandboxes(%__MODULE__{} = conn, labels \\ %{}, opts \\ []) do
    with {:ok, labels} <- owned_labels(labels) do
      selector = labels |> Enum.sort() |> Enum.map_join(",", fn {k, v} -> "#{k}=#{v}" end)
      list_pages(conn, selector, "", [], opts)
    end
  end

  @doc """
  The other HAL-C2 environments that have sandboxes on the gateway, in any
  workspace: the distinct values of the owner label that are not this MC's, sorted.
  Sandboxes without the label are not HAL-C2's and do not count. Read-only.
  """
  def other_environments(%__MODULE__{} = conn, opts \\ []) do
    all = %WorkspaceSelector{selection: {:all_workspaces, %Datamodel.AllWorkspaces{}}}

    with {:ok, sandboxes} <- list_pages(conn, all, "", "", [], opts, fn _ -> true end) do
      others =
        for %{labels: labels} <- sandboxes,
            owner = labels[OpenShell.owner_label()],
            owner not in [nil, "", OpenShell.owner()],
            uniq: true,
            do: owner

      {:ok, Enum.sort(others)}
    end
  end

  defp list_pages(conn, selector, token, acc, opts) do
    list_pages(conn, scope(), selector, token, acc, opts, &owned?/1)
  end

  defp list_pages(conn, scope, selector, token, acc, opts, keep) do
    request = %Pb.ListSandboxesRequest{
      workspace_scope: scope,
      label_selector: selector,
      page_size: 500,
      page_token: token
    }

    with {:ok, %Pb.ListSandboxesResponse{sandboxes: page, next_page_token: next}} <-
           call(conn, :list_sandboxes, request, opts) do
      # For this MC's sandboxes the selector already asks for the owner label; `keep`
      # is the MC's own check.
      acc = acc ++ (page |> Enum.map(&sandbox/1) |> Enum.filter(keep))

      if next in [nil, ""],
        do: {:ok, acc},
        else: list_pages(conn, scope, selector, next, acc, opts, keep)
    end
  end

  @doc """
  Deletes sandbox `name` if this MC owns it, and returns once it is gone: `:ok`
  when the gateway deleted it, when it was already gone, or, for a deletion the
  gateway only accepted, once GetSandbox no longer finds it (or finds another
  sandbox under its name). Waiting gives up after `:delete_timeout` ms (#{120_000})
  with `{:error, {:delete_pending, id}}`. `{:error, :not_owned}` for a sandbox this
  MC did not create; `{:error, {:deletion_outcome, outcome}}` for an outcome that
  does not say it was deleted.
  """
  def delete_sandbox(%__MODULE__{} = conn, name, opts \\ []) do
    case get_sandbox(conn, name, opts) do
      {:ok, %{id: id}} ->
        request = %Pb.DeleteSandboxRequest{
          workspace_scope: scope(),
          name: name,
          allow_missing: true
        }

        with {:ok, %Pb.DeleteSandboxResponse{} = response} <-
               call(
                 conn,
                 :delete_sandbox,
                 request,
                 Keyword.put_new(opts, :timeout, @delete_call_timeout)
               ),
             do: deleted(conn, name, id, response, opts)

      {:error, %{status: :not_found}} ->
        :ok

      error ->
        error
    end
  end

  defp deleted(_conn, _name, _id, %{outcome: outcome}, _opts)
       when outcome in [:DELETION_OUTCOME_COMPLETED, :DELETION_OUTCOME_ALREADY_ABSENT],
       do: :ok

  # The gateway's record still exists: watch for it to go, as OpenShell's own
  # `wait_deleted` does (250 ms, doubling to 2 s).
  defp deleted(conn, name, id, %{outcome: :DELETION_OUTCOME_ACCEPTED} = response, opts) do
    id = if response.sandbox_id in [nil, ""], do: id, else: response.sandbox_id
    deadline = now() + Keyword.get(opts, :delete_timeout, 120_000)
    await_deleted(conn, name, id, deadline, 250, opts)
  end

  defp deleted(_conn, _name, _id, %{outcome: outcome}, _opts),
    do: {:error, {:deletion_outcome, outcome}}

  defp await_deleted(conn, name, id, deadline, delay, opts) do
    request = %Pb.GetSandboxRequest{workspace_scope: scope(), name: name}

    case call(conn, :get_sandbox, request, opts) do
      {:error, %{status: :not_found}} ->
        :ok

      {:ok, %Pb.SandboxResponse{sandbox: %Pb.Sandbox{metadata: %{id: other}}}} when other != id ->
        :ok

      {:ok, _} ->
        case deadline - now() do
          left when left <= 0 ->
            {:error, {:delete_pending, id}}

          left ->
            Process.sleep(min(delay, left))
            await_deleted(conn, name, id, deadline, min(delay * 2, 2_000), opts)
        end

      error ->
        error
    end
  end

  defp now, do: System.monotonic_time(:millisecond)

  @doc """
  Makes provider profile `profile` (a `%ProviderProfile{}`) the one by its id in
  this MC's workspace: a gateway imports profiles only when asked (OpenShell 0.1.7
  starts with none), so one it lacks is imported. One it has already, imported here
  before or by anyone else, must say what `profile` does of where its credentials
  go and how: `{:error, {:profile_differs, id}}` otherwise, and nothing is changed.
  Each call waits `:timeout` ms (#{@setup_timeout}).
  """
  def ensure_profile(%__MODULE__{} = conn, %Pb.ProviderProfile{id: id} = profile, opts \\ []) do
    opts = Keyword.put_new(opts, :timeout, @setup_timeout)

    case get_profile(conn, id, opts) do
      {:ok, found} ->
        same_profile(found, profile)

      {:error, %{status: :not_found}} ->
        request = %Pb.ImportProviderProfilesRequest{
          workspace_scope: scope(),
          profiles: [%Pb.ProviderProfileImportItem{profile: profile, source: "hal-c2"}]
        }

        case call(conn, :import_provider_profiles, request, opts) do
          {:ok, %Pb.ImportProviderProfilesResponse{imported: true}} ->
            :ok

          # Refused, as when another MC on the gateway imported it first: whatever
          # the gateway now has by its id must still be `profile`.
          {:ok, %Pb.ImportProviderProfilesResponse{diagnostics: diagnostics}} ->
            case get_profile(conn, id, opts) do
              {:ok, found} -> same_profile(found, profile)
              _ -> {:error, {:profile_refused, id, Enum.map(diagnostics, & &1.message)}}
            end

          error ->
            error
        end

      error ->
        error
    end
  end

  defp get_profile(conn, id, opts) do
    request = %Pb.GetProviderProfileRequest{workspace_scope: scope(), id: id}

    with {:ok, %Pb.ProviderProfileResponse{profile: %Pb.ProviderProfile{} = found}} <-
           call(conn, :get_provider_profile, request, opts),
         do: {:ok, found}
  end

  defp same_profile(found, wanted) do
    if credential_boundary(found) == credential_boundary(wanted),
      do: :ok,
      else: {:error, {:profile_differs, wanted.id}}
  end

  # What of a profile decides where its credentials reach and how: not its names,
  # descriptions, category or provenance, nor the owners the gateway derives.
  defp credential_boundary(%Pb.ProviderProfile{} = profile) do
    {Enum.map(profile.credentials, &%{&1 | description: "", token_grant_owners: []}),
     profile.endpoints, profile.binaries, profile.files, profile.inference_capable}
  end

  @doc """
  Creates provider `name` of profile `type` (`ensure_profile/3`) holding
  `credentials` (`%{"ANTHROPIC_API_KEY" => key}`), with this MC's owner label. A
  sandbox created with it in `:providers` gets the credentials as OpenShell injects
  them, never as an environment value the MC set. Nothing here reads them back.
  Waits `:timeout` ms (#{@setup_timeout}) for the answer.
  """
  def create_provider(%__MODULE__{} = conn, name, type, credentials, opts \\ []) do
    opts = Keyword.put_new(opts, :timeout, @setup_timeout)

    with {:ok, labels} <- owned_labels(Keyword.get(opts, :labels, %{})) do
      request = %Pb.CreateProviderRequest{
        workspace_scope: scope(),
        provider: %HalC2.OpenShell.Proto.Openshell.Datamodel.V1.Provider{
          metadata: %HalC2.OpenShell.Proto.Openshell.Datamodel.V1.ObjectMeta{
            name: name,
            labels: labels
          },
          type: type,
          credentials: Map.new(credentials),
          # Its profile is this workspace's (`ensure_profile/3`), not one of the
          # gateway's by the same id.
          profile_workspace: OpenShell.workspace()
        }
      }

      with {:ok, %Pb.ProviderResponse{}} <- call(conn, :create_provider, request, opts), do: :ok
    end
  end

  @doc "The names of this MC's providers that carry every label in `labels`."
  def list_providers(%__MODULE__{} = conn, labels \\ %{}, opts \\ []) do
    with {:ok, providers} <- providers(conn, labels, opts),
         do: {:ok, Enum.map(providers, & &1.name)}
  end

  @doc "As `list_providers/3`, each provider as `%{name, labels}`."
  def providers(%__MODULE__{} = conn, labels \\ %{}, opts \\ []) do
    with {:ok, labels} <- owned_labels(labels) do
      selector = labels |> Enum.sort() |> Enum.map_join(",", fn {k, v} -> "#{k}=#{v}" end)
      provider_pages(conn, selector, "", [], opts)
    end
  end

  defp provider_pages(conn, selector, token, acc, opts) do
    request = %Pb.ListProvidersRequest{
      workspace_scope: scope(),
      label_selector: selector,
      page_size: 500,
      page_token: token
    }

    with {:ok, %Pb.ListProvidersResponse{providers: page, next_page_token: next}} <-
           call(conn, :list_providers, request, opts) do
      owner = OpenShell.owner()

      owned =
        for %{metadata: %{name: name, labels: labels}} <- page,
            labels[OpenShell.owner_label()] == owner,
            do: %{name: name, labels: labels}

      acc = acc ++ owned
      if next in [nil, ""], do: {:ok, acc}, else: provider_pages(conn, selector, next, acc, opts)
    end
  end

  @doc """
  Deletes provider `name` if this MC owns it, read from its labels (never its
  credentials): `:ok` once the gateway says it is gone, already or now.
  `{:error, :not_owned}` for a provider this MC did not create,
  `{:error, {:delete_pending, name}}` for a deletion the gateway only accepted, and
  `{:error, {:deletion_outcome, outcome}}` for one that does not say it was deleted.
  """
  def delete_provider(%__MODULE__{} = conn, name, opts \\ []) do
    get = %Pb.GetProviderRequest{workspace_scope: scope(), name: name}

    request = %Pb.DeleteProviderRequest{
      workspace_scope: scope(),
      name: name,
      allow_missing: true
    }

    with {:ok, %Pb.ProviderResponse{provider: %{metadata: %{labels: labels}}}} <-
           call(conn, :get_provider, get, opts),
         true <- owned?(%{labels: labels}) || {:error, :not_owned},
         {:ok, %Pb.DeleteProviderResponse{outcome: outcome}} <-
           call(conn, :delete_provider, request, opts) do
      case outcome do
        o when o in [:DELETION_OUTCOME_COMPLETED, :DELETION_OUTCOME_ALREADY_ABSENT] -> :ok
        :DELETION_OUTCOME_ACCEPTED -> {:error, {:delete_pending, name}}
        other -> {:error, {:deletion_outcome, other}}
      end
    else
      {:error, %{status: :not_found}} -> :ok
      # A provider the gateway shows without its metadata is not known to be ours.
      {:ok, _} -> {:error, :not_owned}
      error -> error
    end
  end

  @doc """
  The policy sandbox `name` runs under as the gateway composed it, a gateway-wide
  policy included: `{:ok, %SandboxPolicy{}}` for a sandbox this MC owns.
  """
  def sandbox_policy(%__MODULE__{} = conn, name, opts \\ []) do
    request = %HalC2.OpenShell.Proto.Openshell.Sandbox.V1.GetSandboxConfigRequest{
      workspace_scope: scope(),
      name: name
    }

    with {:ok, _} <- get_sandbox(conn, name, opts),
         {:ok, %{policy: policy}} <- call(conn, :get_sandbox_config, request, opts) do
      {:ok, policy}
    end
  end

  @doc """
  Starts `command` in sandbox `name` on a full-duplex stream owned by the caller,
  and returns its `HalC2.OpenShell.Exec`. Options: `:workdir`, `:environment`,
  `:tty` (false), `:timeout_seconds` (none). See `HalC2.OpenShell.Exec` for the
  messages it sends and how to write to it.

  The sandbox must be this MC's (`get_sandbox/3`): one it does not own, or that
  does not exist, is `{:error, :not_owned}` or the gateway's error, with no stream
  opened. The gateway takes an exec by name, so this is a check before the call.

  Each exec has a connection of its own, closed when it ends: a write still
  waiting on a command that stopped reading is queued on its connection, and must
  not hold up, or outlive, anything else on the gateway. The check goes over it too,
  so an exec needs nothing of a `conn` whose own connection broke (#3990).
  """
  def exec(%__MODULE__{dial: dial} = conn, name, command, opts \\ []) do
    start = %Pb.ExecSandboxRequest{
      workspace_scope: scope(),
      sandbox: name,
      command: command,
      workdir: Keyword.get(opts, :workdir, ""),
      environment: Map.new(Keyword.get(opts, :environment, %{})),
      tty: Keyword.get(opts, :tty, false),
      execution_timeout:
        case Keyword.get(opts, :timeout_seconds) do
          nil -> nil
          seconds -> %Google.Protobuf.Duration{seconds: seconds}
        end
    }

    dial = fn ->
      with {:ok, channel} <- dial(within(opts, dial)) do
        conn = %{conn | channel: channel}

        with {:error, _} = error <- get_sandbox(conn, name, within(opts)) do
          disconnect(conn)
          error
        else
          {:ok, _sandbox} -> {:ok, channel}
        end
      end
    end

    Exec.start(dial, start, Keyword.get(opts, :owner, self()))
  end

  # An exec started for a caller with a `:deadline` opens its connection, and then
  # checks the sandbox, each within what is left of it by then. The connection's
  # TLS handshake has the same bound: gRPC's `:connect_timeout` alone stops waiting
  # but leaves a handshake that never ends to be shut down, seconds later.
  defp within(opts) do
    case Keyword.fetch(opts, :deadline) do
      {:ok, deadline} ->
        Keyword.put(opts, :timeout, min(Keyword.get(opts, :timeout, @timeout), left(deadline)))

      :error ->
        opts
    end
  end

  defp within(opts, {target, dial_opts} = dial) do
    case Keyword.fetch(opts, :deadline) do
      {:ok, deadline} ->
        left = left(deadline)

        dial_opts =
          dial_opts
          |> Keyword.put(:connect_timeout, left)
          |> Keyword.put(:adapter_opts, transport_opts: [timeout: left])

        {target, dial_opts}

      :error ->
        dial
    end
  end

  defp left(deadline), do: max(deadline - now(), 1)

  # OpenShell 0.1.7's supervisor queues at most 4 MiB of a command's stdin that the
  # command has not read (`MAX_PENDING_INPUT`), and input past that is not held back
  # by flow control: it ends the command with exit status 74 and, on purpose, no
  # output. A piece of half that, given to a command that exits before the next
  # starts, never fills the queue however slowly the command reads.
  @piece 2 * 1024 * 1024

  @doc "The most stdin `write_file/5` gives one command."
  def piece_bytes, do: @piece

  @doc """
  Writes `source` (an iodata or a local file as `{:file, path}`) to file `path` in
  sandbox `name`, replacing it. It goes in pieces of at most `piece_bytes/0`, in
  order, each on the stdin of a command of its own (`cat > path`, then
  `cat >> path`) that has exited 0 before the next piece starts, so OpenShell never
  holds more than one piece of it. `:ok` once the last piece is written.

  The whole write has one deadline, `:upload_timeout` ms from the call (600_000);
  past it, `{:error, :timeout}`, and no further piece starts. A command that fails
  is `{:error, {:upload_failed, code, stderr}}`, OpenShell's refusal of its input
  among them (code 74 with no stderr), and a file that cannot be read
  `{:error, {:read, reason}}`. The gateway's own refusal is its `%{status, message}`;
  a connection to it that could not be made, or ended with no word from it, is
  `{:error, {:broken, reason}}`. However it returns, no command of it is left running.
  """
  def write_file(%__MODULE__{} = conn, name, path, source, opts \\ []) do
    deadline = now() + Keyword.get(opts, :upload_timeout, 600_000)
    opts = Keyword.put(opts, :deadline, deadline)

    pieces(source, fn piece, index ->
      with {:error, reason} <- put_piece(conn, name, path, piece, index, opts),
           do: {:error, broken(reason)}
    end)
  end

  # What `write_file/5` says of a piece's error. The gateway answers with a gRPC
  # status, and grpc gives a call its connection dropped one too (`:unavailable`);
  # whatever else ended the piece is its connection's end.
  defp broken(reason) when reason in [:timeout, :not_owned], do: reason
  defp broken({:upload_failed, _code, _stderr} = reason), do: reason
  defp broken(%{status: _} = reason), do: reason
  defp broken(reason), do: {:broken, reason}

  # Hands `fun` each piece of `source` with its index, until one is not `:ok`; an
  # empty source is one empty piece, so the file is still made. A `{:file, path}` is
  # a local file the MC itself chose to write.
  # sobelow_skip ["Traversal.FileModule"]
  defp pieces({:file, path}, fun) do
    case File.open(path, [:read, :binary, :raw]) do
      {:ok, file} ->
        try do
          file_pieces(file, 0, fun)
        after
          File.close(file)
        end

      {:error, reason} ->
        {:error, {:read, reason}}
    end
  end

  defp pieces(iodata, fun), do: binary_pieces(IO.iodata_to_binary(iodata), 0, fun)

  defp file_pieces(file, index, fun) do
    case IO.binread(file, @piece) do
      :eof when index == 0 -> fun.("", 0)
      :eof -> :ok
      {:error, reason} -> {:error, {:read, reason}}
      piece -> with :ok <- fun.(piece, index), do: file_pieces(file, index + 1, fun)
    end
  end

  defp binary_pieces(<<piece::binary-size(@piece), rest::binary>>, index, fun) when rest != "" do
    with :ok <- fun.(piece, index), do: binary_pieces(rest, index + 1, fun)
  end

  defp binary_pieces(piece, index, fun), do: fun.(piece, index)

  defp put_piece(conn, name, path, piece, index, opts) do
    deadline = opts[:deadline]
    script = if index == 0, do: ~s(cat > "$1"), else: ~s(cat >> "$1")

    with :ok <- if(now() < deadline, do: :ok, else: {:error, :timeout}),
         {:ok, exec} <-
           started(exec(conn, name, ["sh", "-c", script, "sh", path], opts), deadline) do
      # The writer is its own process: a write waits on flow control for as long as
      # the sandbox does not read, and only killing the writer ends that wait.
      {writer, ref} =
        spawn_monitor(fn ->
          exit({:written, with(:ok <- Exec.send_stdin(exec, piece), do: Exec.close_stdin(exec))})
        end)

      try do
        await_piece(exec, ref, [], deadline)
      after
        Process.demonitor(ref, [:flush])
        Process.exit(writer, :kill)
        Exec.cancel(exec)
        flush(exec)
      end
    end
  end

  # A start that failed for want of time is the write's timeout.
  defp started({:ok, exec}, _deadline), do: {:ok, exec}

  defp started(error, deadline) do
    if now() >= deadline, do: {:error, :timeout}, else: error
  end

  # Once cancelled, the exec sends nothing more; what it already sent is the write's.
  defp flush(exec) do
    receive do
      {:openshell_exec, ^exec, _} -> flush(exec)
    after
      0 -> :ok
    end
  end

  # Until the command exits or the deadline passes. A write the stream refused is not
  # the answer: how the command ended says why, so that is still awaited.
  defp await_piece(exec, writer, stderr, deadline) do
    receive do
      {:DOWN, ^writer, :process, _, {:written, _}} ->
        await_piece(exec, nil, stderr, deadline)

      {:DOWN, ^writer, :process, _, reason} ->
        {:error, {:writer, reason}}

      {:openshell_exec, ^exec, {:stdout, _}} ->
        await_piece(exec, writer, stderr, deadline)

      {:openshell_exec, ^exec, {:stderr, data}} ->
        stderr = [stderr, data] |> IO.iodata_to_binary() |> binary_part_tail(4096)
        await_piece(exec, writer, stderr, deadline)

      {:openshell_exec, ^exec, {:exit, 0}} ->
        :ok

      {:openshell_exec, ^exec, {:exit, code}} ->
        {:error, {:upload_failed, code, IO.iodata_to_binary(stderr)}}

      {:openshell_exec, ^exec, {:error, reason}} ->
        {:error, reason}
    after
      max(deadline - now(), 0) -> {:error, :timeout}
    end
  end

  defp binary_part_tail(bin, max) when byte_size(bin) <= max, do: bin
  defp binary_part_tail(bin, max), do: binary_part(bin, byte_size(bin) - max, max)

  @doc """
  The parts of an `openshell.v1.Sandbox` the MC uses:
  `%{id, name, labels, phase, exit_code, workspace}`; `phase` is an atom such as
  `:ready`, `:provisioning`, `:error` or `:deleting`.
  """
  def sandbox(%Pb.Sandbox{metadata: meta, status: status}) do
    meta = meta || %HalC2.OpenShell.Proto.Openshell.Datamodel.V1.ObjectMeta{}

    %{
      id: meta.id,
      name: meta.name,
      labels: meta.labels || %{},
      workspace: meta.workspace,
      phase: phase(status && status.phase),
      exit_code: status && status.exit_code
    }
  end

  @phases %{
    SANDBOX_PHASE_PROVISIONING: :provisioning,
    SANDBOX_PHASE_READY: :ready,
    SANDBOX_PHASE_ERROR: :error,
    SANDBOX_PHASE_DELETING: :deleting,
    SANDBOX_PHASE_STOPPING: :stopping,
    SANDBOX_PHASE_STOPPED: :stopped,
    SANDBOX_PHASE_STARTING: :starting,
    SANDBOX_PHASE_COMPLETED: :completed,
    SANDBOX_PHASE_SUSPENDING: :suspending,
    SANDBOX_PHASE_SUSPENDED: :suspended
  }

  defp phase(phase), do: Map.get(@phases, phase, :unknown)

  defp service_status(:SERVICE_STATUS_HEALTHY), do: :healthy
  defp service_status(:SERVICE_STATUS_DEGRADED), do: :degraded
  defp service_status(:SERVICE_STATUS_UNHEALTHY), do: :unhealthy
  defp service_status(_), do: :unspecified

  defp owned?(%{labels: labels}), do: labels[OpenShell.owner_label()] == OpenShell.owner()

  # The caller's labels with this MC's owner label, checked against what the
  # gateway would accept so a bad one fails here with its name.
  defp owned_labels(labels) do
    labels = Map.new(labels, fn {k, v} -> {to_string(k), to_string(v)} end)

    case Enum.find(labels, fn {k, v} -> not valid_label?(k, v) end) do
      nil ->
        if Map.has_key?(labels, OpenShell.owner_label()) and
             labels[OpenShell.owner_label()] != OpenShell.owner(),
           do: {:error, :owner_label_reserved},
           else: {:ok, Map.put(labels, OpenShell.owner_label(), OpenShell.owner())}

      {k, _} ->
        {:error, {:bad_label, k}}
    end
  end

  defp valid_label?(key, value) do
    name = key |> String.split("/") |> List.last()

    byte_size(key) <= 316 and byte_size(name) <= 63 and Regex.match?(@label_key, key) and
      Regex.match?(@label_value, value)
  end

  # No request sets `request_id`. The gateway keeps each one for a day, at most
  # 1,000 a caller, so a retry with it replays; the MC never retries by ID, so each
  # would only take a slot (#1883).
  defp scope, do: %WorkspaceSelector{selection: {:workspace, OpenShell.workspace()}}

  # One unary call: `{:ok, response}` or `{:error, %{status, message}}`, where
  # `status` is the gRPC status as an atom (`:not_found`, `:permission_denied`, ...).
  defp call(%__MODULE__{channel: channel}, rpc, request, opts) do
    case apply(Stub, rpc, [channel, request, [timeout: Keyword.get(opts, :timeout, @timeout)]]) do
      {:ok, response} -> {:ok, response}
      {:error, %GRPC.RPCError{} = error} -> {:error, rpc_error(error)}
      {:error, reason} -> {:error, %{status: :unavailable, message: inspect(reason)}}
    end
  catch
    :exit, reason -> {:error, %{status: :unavailable, message: inspect(reason)}}
  end

  @doc false
  def rpc_error(%GRPC.RPCError{status: status, message: message}),
    do: %{status: status_name(status), message: message}

  @statuses %{
    0 => :ok,
    1 => :cancelled,
    2 => :unknown,
    3 => :invalid_argument,
    4 => :deadline_exceeded,
    5 => :not_found,
    6 => :already_exists,
    7 => :permission_denied,
    8 => :resource_exhausted,
    9 => :failed_precondition,
    10 => :aborted,
    11 => :out_of_range,
    12 => :unimplemented,
    13 => :internal,
    14 => :unavailable,
    15 => :data_loss,
    16 => :unauthenticated
  }

  defp status_name(status), do: Map.get(@statuses, status, :unknown)
end

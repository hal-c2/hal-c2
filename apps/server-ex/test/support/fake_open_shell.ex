defmodule HalC2.Test.FakeOpenShell do
  @moduledoc """
  A stand-in OpenShell gateway: Bandit serving the `openshell.v1.OpenShell` methods
  the MC uses over HTTP/2 and TLS, asking for a client certificate the way the
  real one does (optional at the handshake, required by every method but
  `Health`). `start/2` issues a CA, the gateway's certificate and a client
  certificate into `dir`, laid out like `HalC2.OpenShell.pki_dir/0`.

  Sandboxes live in an Agent. `ExecSandboxInteractive` runs `opts[:exec]`, a
  `fn command, io -> ... end` (or `fn command, io, start`) given the start request's command and an `io` it
  reads stdin from (`read.(io)` gives `{:data, binary}` or `:eof`) and writes
  events to (`stdout.(data)`, `exit.(code)`). The default echoes stdin to stdout
  and exits 0. Every request is also sent to `opts[:notify]` as
  `{:openshell_request, method, request}`.

  The real gateway ends each response with `grpc-status` trailers; Bandit sends
  none, which the client takes as OK, and errors go in the response headers
  (gRPC's trailers-only form).
  """

  import HalC2.Test.Shell, only: [sh: 1]

  alias HalC2.OpenShell.Proto.Openshell.Datamodel.V1.ObjectMeta
  alias HalC2.OpenShell.Proto.Openshell.V1, as: Pb

  @doc """
  Starts the fake and returns `%{port, endpoint, credentials, server, store}`.
  Options: `:version` ("0.1.7"), `:roles` (["openshell-user"]), `:exec`,
  `:notify`, `:widen`, a `fn policy -> policy end` standing for a gateway-wide
  policy that `GetSandboxConfig` answers with on top of a sandbox's own,
  `:get_sandbox` (a function GetSandbox runs before it answers), and
  `:delete`: how DeleteSandbox answers, `:completed` (the default),
  `:unspecified`, `{:accepted, n}` (the sandbox goes after `n` more GetSandbox
  calls, or never for `:never`) or `:replaced` (another sandbox takes its name), and
  `:delete_provider`: how DeleteProvider answers, `:completed` (the default),
  `:accepted` (the provider stays) or `:unspecified`, and `:max_input`: a number of
  bytes past which a command's stdin ends it with exit status 74 and no output, as
  0.1.7's supervisor does once more input arrives than it queues (4 MiB) for a
  command that has read none of it (none by default).

  As 0.1.7's, it starts with no provider profiles (`:profiles`, a list of
  `%ProviderProfile{}`, puts some there as if imported), and CreateProvider refuses
  a type no profile of the provider's workspace has, or a credential its profile
  does not declare. ImportProviderProfiles refuses an id it has already, and
  CreateSandbox a policy 0.1.7's validator refuses (`FakeOpenShell.Validator`).
  """
  def start(dir, opts \\ []) do
    credentials = issue(dir)

    {:ok, store} =
      Agent.start_link(fn ->
        %{
          sandboxes: %{},
          deleting: %{},
          workspaces: MapSet.new(),
          providers: %{},
          profiles: Map.new(opts[:profiles] || [], &{&1.id, &1}),
          policies: %{}
        }
      end)

    config = Map.new(opts) |> Map.put(:store, store)

    {:ok, server} =
      Bandit.start_link(
        plug: {__MODULE__.Plug, config},
        scheme: :https,
        ip: {127, 0, 0, 1},
        port: 0,
        startup_log: false,
        thousand_island_options: [
          # DER rather than paths: ssl caches a PEM file by its path, and a test that
          # rotates the certificates in place needs the new ones.
          transport_options: [
            cert: der(Path.join([dir, "server", "tls.crt"])),
            key: der(Path.join([dir, "server", "tls.key"])),
            alpn_preferred_protocols: ["h2"],
            cacerts: [der(Path.join(dir, "client-ca.crt"))],
            verify: :verify_peer,
            fail_if_no_peer_cert: false
          ]
        ]
      )

    Agent.update(store, &Map.put(&1, :server, server))
    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)

    %{
      port: port,
      endpoint: "https://127.0.0.1:#{port}",
      credentials: credentials,
      server: server,
      store: store
    }
  end

  @doc "Whether the certificate at `cert` was signed by the CA certificate at `ca`."
  def signed_by?(cert, ca) do
    match?({:ok, _}, :public_key.pkix_path_validation(der(ca), [der(cert)], []))
  end

  defp der(path) do
    case :public_key.pem_decode(File.read!(path)) do
      [{:Certificate, der, _}] -> der
      [{type, der, _}] -> {type, der}
    end
  end

  @doc """
  Sets `:hal_c2` app env keys for one test and puts the previous values back when
  it exits. Call it from `setup`.
  """
  def put_env(env) do
    previous = for {key, _} <- env, do: {key, Application.fetch_env(:hal_c2, key)}
    for {key, value} <- env, do: Application.put_env(:hal_c2, key, value)

    ExUnit.Callbacks.on_exit(fn ->
      for {key, value} <- previous do
        case value do
          {:ok, value} -> Application.put_env(:hal_c2, key, value)
          :error -> Application.delete_env(:hal_c2, key)
        end
      end
    end)
  end

  @doc """
  Installs `gateway` for review sandboxes: this home's state naming it, on Podman,
  and its reaper's units (`HalC2.OpenShell.Service.reaper/1`) under the app env's
  `:service_user_home`, which must be set: they are never written to the real one.
  """
  def install!(gateway) do
    home = Application.fetch_env!(:hal_c2, :service_user_home)
    manager = HalC2.OpenShell.Service.manager()

    for {path, unit} <- HalC2.OpenShell.Service.reaper(manager) do
      true = String.starts_with?(path, home <> "/")
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, unit)
    end

    File.write!(
      HalC2.OpenShell.state_path(),
      JSON.encode!(%{"endpoint" => gateway.endpoint, "driver" => "podman"})
    )
  end

  @doc """
  A gateway release `{release, archive}` for `HalC2.OpenShell.Install.install/1`'s
  `:release` and `:archive`, whose binary is a shell script. Each `generate-certs`
  copies the next certificate set queued in `control/sets` (`queue_certificates/1`;
  a CA's certificate, the gateway's and a client certificate from it) and adds a CA
  key and the token key, and fails when none is left; `config preflight` exits with the number in
  `control/preflight` (0 if there is none), after sleeping the seconds in
  `control/hang` if there is one, its pid in `control/hung`. Anything else prints its environment
  and arguments. Every call is appended to `control/calls`.
  """
  def release(control, archives, version) do
    script = """
    #!/bin/sh
    control=#{sh(control)}
    echo "$*" >> "$control/calls"
    case "$1" in
      generate-certs)
        out="$3"
        set=$(ls "$control/sets" 2>/dev/null | sort | head -n 1)
        [ -n "$set" ] || { echo "no certificates queued" >&2; exit 1; }
        mkdir -p "$out/jwt"
        cp -R "$control/sets/$set/." "$out/"
        rm -rf "$control/sets/$set"
        echo key > "$out/ca.key"
        echo s > "$out/jwt/signing.pem"; echo p > "$out/jwt/public.pem"; echo k > "$out/jwt/kid"
        exit 0 ;;
      config)
        [ -f "$control/hang" ] && { echo $$ > "$control/hung"; exec sleep "$(cat "$control/hang")"; }
        echo "preflight checked $*"
        exit "$(cat "$control/preflight" 2>/dev/null || echo 0)" ;;
    esac
    env | sort
    echo "args: $*"
    """

    File.mkdir_p!(control)
    archive = tar(archives, "gateway-#{version}.tar.gz", [{~c"openshell-gateway", script}])

    {%{
       name: "openshell-gateway-#{version}.tar.gz",
       url: "unused",
       sha256: :crypto.hash(:sha256, File.read!(archive)) |> Base.encode16(case: :lower),
       version: version
     }, archive}
  end

  @doc """
  Queues the certificate sets the next two `generate-certs` calls of a release in
  `control` copy: an install or a rotation makes two, one for the gateway and one
  for the CA of the MC's client certificate. Replaces what was queued; returns the
  CA certificates in order.
  """
  def queue_certificates(control) do
    sets = Path.join(control, "sets")
    File.rm_rf!(sets)

    for n <- 1..2 do
      dir = Path.join(sets, Integer.to_string(n))
      issue(dir, :one_ca)
      File.read!(Path.join(dir, "ca.crt"))
    end
  end

  @doc "A gzipped tar at `dir/name` holding `entries` (`{charlist name, contents}`)."
  def tar(dir, name, entries) do
    File.mkdir_p!(dir)
    path = Path.join(dir, name)
    :ok = :erl_tar.create(to_charlist(path), entries, [:compressed])
    path
  end

  @doc "Puts a sandbox in the fake's store as if someone had created it."
  def put_sandbox(%{store: store}, name, labels) do
    Agent.update(store, &put_in(&1, [:sandboxes, name], sandbox(name, labels)))
  end

  def sandboxes(%{store: store}), do: Agent.get(store, & &1.sandboxes)

  @doc "Takes a sandbox out of the fake's store as if its review had ended."
  def delete_sandbox(%{store: store}, name),
    do: Agent.update(store, &update_in(&1.sandboxes, fn all -> Map.delete(all, name) end))

  @doc "Puts a provider in the fake's store as if someone had created it."
  def put_provider(%{store: store}, name, labels) do
    entry = %{type: "openai", credentials: %{}, labels: labels}
    Agent.update(store, &put_in(&1, [:providers, name], entry))
  end

  @doc "Makes DeleteProvider answer as `:delete_provider` (`start/2`) says, from now on."
  def provider_deletions(%{store: store}, mode),
    do: Agent.update(store, &Map.put(&1, :delete_provider, mode))

  @doc """
  Makes each method of `methods` (gRPC names, "ListSandboxes") fail with UNAVAILABLE
  from now on, as a gateway that answers some calls and not others; `[]` heals it.
  """
  def failing(%{store: store}, methods),
    do: Agent.update(store, &Map.put(&1, :failing, methods))

  @doc """
  Makes the next calls of `methods` (gRPC names, one call per entry) do their work
  and answer DEADLINE_EXCEEDED, as a gateway whose answer came after the caller's
  deadline; `[]` heals it.
  """
  def lose(%{store: store}, methods),
    do: Agent.update(store, &Map.put(&1, :lost, methods))

  @doc """
  Makes the next `count` CreateSandbox calls keep the sandbox's record and answer
  INTERNAL, as Podman's overlay mount refused as `device or resource busy` (#2543).
  """
  def busy(%{store: store}, count),
    do: Agent.update(store, &Map.put(&1, :busy, count))

  @doc """
  Makes the next `count` DeleteSandbox calls answer FAILED_PRECONDITION and delete
  nothing, as a driver still at work on the sandbox (#3618).
  """
  def refuse_delete(%{store: store}, count),
    do: Agent.update(store, &Map.put(&1, :refuse_delete, count))

  @doc "The tasks process `pid` started that still run, its deletions off the server among them."
  def tasks_of(pid) do
    for task <- Process.list(),
        {:dictionary, kept} <- [Process.info(task, :dictionary)],
        List.first(kept[:"$callers"] || []) == pid,
        do: task
  end

  @doc """
  How the next pieces of a file put in a sandbox (`Client.write_file/5`) are answered,
  one entry each: `:ok`, or `{status, message}`, a gRPC error answered once the piece
  was written, as a gateway that lost the command's relay (#3924), or a connection
  broken once the piece was written (#3990): `:closed`, the piece's own; `:down`, every
  one the gateway has; `:refused`, the piece's own, and no new one is taken from then on;
  `:ended`, no more than its stream, with no word of how its command ended. `[]` heals
  it, but for `:refused`.
  """
  def answer_pieces(%{store: store}, answers),
    do: Agent.update(store, &Map.put(&1, :pieces, answers))

  @doc "The providers in the fake's store, by name: `%{type, credentials, labels}`."
  def providers(%{store: store}), do: Agent.get(store, & &1.providers)

  @doc "The provider profiles in the fake's store, by id."
  def profiles(%{store: store}), do: Agent.get(store, & &1.profiles)

  @doc "A certificate chain from a CA of its own, for a client the gateway must not trust."
  def stranger(dir) do
    issue(dir)

    [
      ca: Path.join(dir, "ca.crt"),
      cert: Path.join([dir, "client", "tls.crt"]),
      key: Path.join([dir, "client", "tls.key"])
    ]
  end

  # `:two_cas` (the default) signs the client certificate with a CA of its own and
  # keeps that CA as `client-ca.crt`, as the MC's installer arranges; `:one_ca` is
  # what the real gateway's `generate-certs` writes.
  defp issue(dir, cas \\ :two_cas) do
    root = fn name ->
      :public_key.pkix_test_root_cert(name, key: {:namedCurve, :secp256r1}, digest: :sha256)
    end

    server_root = root.(~c"fake openshell CA")
    client_root = if cas == :one_ca, do: server_root, else: root.(~c"fake openshell client CA")

    # `pkix_test_data` names the peers itself ("server Peer cert", "client Peer cert").
    peer = fn ->
      [
        key: {:namedCurve, :secp256r1},
        digest: :sha256,
        extensions: [
          {:Extension, {2, 5, 29, 17}, false,
           [{:iPAddress, <<127, 0, 0, 1>>}, {:dNSName, ~c"localhost"}]}
        ]
      ]
    end

    %{server_config: server, client_config: client} =
      :public_key.pkix_test_data(%{
        server_chain: %{root: server_root, intermediates: [], peer: peer.()},
        client_chain: %{root: client_root, intermediates: [], peer: peer.()}
      })

    for {sub, config} <- [{"server", server}, {"client", client}] do
      File.mkdir_p!(Path.join(dir, sub))
      write_pem(Path.join([dir, sub, "tls.crt"]), [{:Certificate, config[:cert], :not_encrypted}])
      {type, der} = config[:key]
      write_pem(Path.join([dir, sub, "tls.key"]), [{type, der, :not_encrypted}])
    end

    write_pem(Path.join(dir, "ca.crt"), [{:Certificate, server_root.cert, :not_encrypted}])

    if cas == :two_cas,
      do:
        write_pem(Path.join(dir, "client-ca.crt"), [
          {:Certificate, client_root.cert, :not_encrypted}
        ])

    [
      ca: Path.join(dir, "ca.crt"),
      cert: Path.join([dir, "client", "tls.crt"]),
      key: Path.join([dir, "client", "tls.key"])
    ]
  end

  defp write_pem(path, entries) do
    File.write!(path, :public_key.pem_encode(entries))
    File.chmod!(path, 0o600)
  end

  @doc false
  def sandbox(name, labels, phase \\ :SANDBOX_PHASE_READY) do
    %Pb.Sandbox{
      metadata: %ObjectMeta{
        id: "id-" <> name,
        name: name,
        labels: labels,
        workspace: "hal-c2"
      },
      status: %Pb.SandboxStatus{phase: phase}
    }
  end

  @doc """
  A container runtime's API on a Unix socket, for `HalC2.OpenShell.Platform`'s
  probe: one JSON document per path in `routes`, 404 otherwise. Returns the socket's
  path, which must fit in 108 bytes, so it is in a short directory relative to the
  working directory. Stops with the test.
  """
  def runtime_socket(routes) do
    short = Path.join("tmp", "os-#{System.unique_integer([:positive])}")
    File.mkdir_p!(short)
    ExUnit.Callbacks.on_exit(fn -> File.rm_rf(short) end)
    path = Path.join(short, "r.sock")

    {:ok, listen} =
      :gen_tcp.listen(0, [:binary, ifaddr: {:local, path}, active: false, packet: :http_bin])

    test = self()

    pid =
      spawn_link(fn ->
        send(test, :listening)
        accept(listen, routes)
      end)

    receive do
      :listening -> :ok
    end

    ExUnit.Callbacks.on_exit(fn -> Process.exit(pid, :kill) end)
    path
  end

  defp accept(listen, routes) do
    {:ok, socket} = :gen_tcp.accept(listen)
    {:ok, {:http_request, :GET, {:abs_path, path}, _}} = :gen_tcp.recv(socket, 0)
    skip_headers(socket)

    {status, body} =
      case routes[path] do
        nil -> {"404 Not Found", "not found"}
        doc -> {"200 OK", Jason.encode!(doc)}
      end

    :ok = :inet.setopts(socket, packet: :raw)

    :gen_tcp.send(socket, [
      "HTTP/1.1 #{status}\r\ncontent-type: application/json\r\ncontent-length: #{byte_size(body)}\r\nconnection: close\r\n\r\n",
      body
    ])

    :gen_tcp.close(socket)
    accept(listen, routes)
  end

  defp skip_headers(socket) do
    case :gen_tcp.recv(socket, 0) do
      {:ok, :http_eoh} -> :ok
      {:ok, _header} -> skip_headers(socket)
    end
  end

  defmodule Plug do
    @moduledoc false
    @behaviour Elixir.Plug

    import Elixir.Plug.Conn

    alias HalC2.OpenShell.Proto.Openshell.V1, as: Pb
    alias HalC2.Test.FakeOpenShell

    @impl true
    def init(config), do: config

    @impl true
    def call(%{path_info: ["openshell.v1.OpenShell", method]} = conn, config) do
      cond do
        method != "Health" and get_peer_data(conn)[:ssl_cert] == nil ->
          error(conn, 16, "no client certificate")

        method in (Agent.get(config.store, & &1[:failing]) || []) ->
          error(conn, 14, "#{method} is unavailable")

        method == "ExecSandboxInteractive" ->
          exec(conn, config)

        true ->
          {:ok, body, conn} = read_body(conn)
          [message] = frames(body) |> elem(0)
          unary(lost(conn, method, config), method, message, config)
      end
    end

    def call(conn, _config), do: send_resp(conn, 404, "")

    # A call `FakeOpenShell.lose/2` named answers DEADLINE_EXCEEDED, whatever it did.
    defp lost(conn, method, config) do
      lost =
        Agent.get_and_update(config.store, fn store ->
          methods = store[:lost] || []

          if method in methods,
            do: {true, Map.put(store, :lost, List.delete(methods, method))},
            else: {false, store}
        end)

      if lost do
        register_before_send(conn, fn conn ->
          %{conn | resp_body: ""}
          |> put_resp_header("grpc-status", "4")
          |> put_resp_header("grpc-message", "Deadline expired before operation could complete")
        end)
      else
        conn
      end
    end

    defp unary(conn, "Health", _body, config),
      do:
        reply(conn, %Pb.HealthResponse{
          status: :SERVICE_STATUS_HEALTHY,
          version: Map.get(config, :version, "0.1.7")
        })

    defp unary(conn, "GetCurrentUser", _body, config) do
      subject =
        case get_peer_data(conn)[:ssl_cert] do
          nil -> ""
          der -> common_name(der)
        end

      reply(conn, %Pb.GetCurrentUserResponse{
        subject: subject,
        roles: Map.get(config, :roles, ["openshell-user"]),
        identity_provider: "mtls"
      })
    end

    defp unary(conn, "GetGatewayInfo", _body, config) do
      reply(conn, %Pb.GetGatewayInfoResponse{
        gateway_version: Map.get(config, :version, "0.1.7"),
        compute_drivers: [%Pb.ComputeDriverInfo{name: "podman"}]
      })
    end

    defp unary(conn, "GetWorkspace", body, config) do
      %{name: name} = Pb.GetWorkspaceRequest.decode(body)
      notify(config, "GetWorkspace", name)

      if Agent.get(config.store, &MapSet.member?(&1.workspaces, name)),
        do: reply(conn, %Pb.GetWorkspaceResponse{}),
        else: error(conn, 5, "workspace not found")
    end

    defp unary(conn, "CreateWorkspace", body, config) do
      %{name: name} = Pb.CreateWorkspaceRequest.decode(body)
      notify(config, "CreateWorkspace", name)
      Agent.update(config.store, &Map.update!(&1, :workspaces, fn w -> MapSet.put(w, name) end))
      reply(conn, %Pb.CreateWorkspaceResponse{})
    end

    # As OpenShell 0.1.7's Docker driver does, a sandbox that asks for resource
    # requests rather than limits only is refused.
    defp unary(conn, "CreateSandbox", body, config) do
      request = Pb.CreateSandboxRequest.decode(body)
      notify(config, "CreateSandbox", request)
      # How long the caller waits: 0.1.7 answers once the sandbox's images are pulled.
      waits(conn, config, "CreateSandbox")

      sandbox = FakeOpenShell.sandbox(request.name, request.labels)
      policy = request.spec && request.spec.policy
      resources = request.spec && request.spec.template && request.spec.template.resources
      # As 0.1.7's, a policy its validator refuses makes no sandbox.
      violations = (policy && FakeOpenShell.Validator.violations(policy)) || []

      cond do
        # As 0.1.7's gateway, whatever the driver.
        String.length(request.name) > 19 ->
          error(
            conn,
            3,
            "name exceeds maximum length (#{String.length(request.name)} > 19)"
          )

        # As 0.1.7's: its workspace volume is at /sandbox.
        Enum.any?(mounts(request), &(&1["target"] == "/sandbox")) ->
          error(conn, 3, "mount target '/sandbox' is reserved for the OpenShell workspace")

        # As 0.1.7's, driver config only where the gateway's config allows it.
        request.spec && request.spec.template && request.spec.template.driver_config &&
            not driver_config?() ->
          error(
            conn,
            9,
            "caller driver config is disabled; a gateway administrator must enable allow_driver_config"
          )

        match?(%Google.Protobuf.Struct{fields: %{"requests" => _}}, resources) ->
          error(conn, 9, "docker compute driver does not support resources.requests.cpu")

        violations != [] ->
          error(conn, 3, "policy contains unsafe content: " <> Enum.join(violations, "; "))

        # As the real one, a name already taken is refused.
        Agent.get(config.store, &Map.has_key?(&1.sandboxes, request.name)) ->
          error(conn, 6, "sandbox already exists")

        Agent.get_and_update(config.store, fn store ->
          busy = Map.get(store, :busy, 0)

          if busy > 0,
            do:
              {true,
               %{store | sandboxes: Map.put(store.sandboxes, request.name, sandbox)}
               |> Map.put(:busy, busy - 1)},
            else: {false, store}
        end) ->
          error(
            conn,
            13,
            "create sandbox failed: podman API error (500): mounting storage for container 37c6345c: creating overlay mount to /var/lib/containers/storage/overlay/1/merged: device or resource busy; cleanup after failed create could not claim the sandbox record: sandbox not found"
          )

        true ->
          Agent.update(config.store, fn store ->
            store
            |> put_in([:sandboxes, request.name], sandbox)
            |> put_in(
              [:policies, request.name],
              policy |> provided(request.spec.providers) |> kept()
            )
          end)

          reply(conn, %Pb.SandboxResponse{sandbox: sandbox})
      end
    end

    defp unary(conn, "GetSandboxConfig", body, config) do
      alias HalC2.OpenShell.Proto.Openshell.Sandbox.V1, as: SandboxPb
      %{name: name} = SandboxPb.GetSandboxConfigRequest.decode(body)
      widen = Map.get(config, :widen, & &1)

      case Agent.get(config.store, & &1.policies[name]) do
        nil ->
          error(conn, 5, "sandbox not found")

        policy ->
          reply(conn, %SandboxPb.GetSandboxConfigResponse{
            policy: widen.(baseline(policy)),
            version: 1
          })
      end
    end

    defp unary(conn, "CreateProvider", body, config) do
      %{provider: provider} = request = Pb.CreateProviderRequest.decode(body)
      notify(config, "CreateProvider", request)
      waits(conn, config, "CreateProvider")

      entry = %{
        type: provider.type,
        credentials: provider.credentials,
        labels: provider.metadata.labels
      }

      profile =
        if provider.profile_workspace == workspace(request.workspace_scope),
          do: Agent.get(config.store, & &1.profiles[provider.type])

      declared = if profile, do: Enum.flat_map(profile.credentials, & &1.env_vars), else: []

      cond do
        # As the real one, a type is a profile imported where the provider looks.
        profile == nil ->
          error(
            conn,
            3,
            "provider profile '#{provider.type}' was not found in the requested scope"
          )

        Enum.any?(Map.keys(provider.credentials), &(&1 not in declared)) ->
          error(conn, 3, "provider credential key is not declared by its profile")

        # A name already taken is refused.
        Agent.get(config.store, &Map.has_key?(&1.providers, provider.metadata.name)) ->
          error(conn, 6, "provider already exists")

        true ->
          Agent.update(config.store, &put_in(&1, [:providers, provider.metadata.name], entry))
          reply(conn, %Pb.ProviderResponse{provider: provider})
      end
    end

    defp unary(conn, "GetProviderProfile", body, config) do
      request = Pb.GetProviderProfileRequest.decode(body)
      notify(config, "GetProviderProfile", request)

      case Agent.get(config.store, & &1.profiles[request.id]) do
        nil -> error(conn, 5, "provider profile not found")
        profile -> reply(conn, %Pb.ProviderProfileResponse{profile: profile})
      end
    end

    defp unary(conn, "ImportProviderProfiles", body, config) do
      request = Pb.ImportProviderProfilesRequest.decode(body)
      notify(config, "ImportProviderProfiles", request)
      waits(conn, config, "ImportProviderProfiles")
      profiles = Enum.map(request.profiles, & &1.profile)
      taken = Agent.get(config.store, & &1.profiles)

      case Enum.filter(profiles, &Map.has_key?(taken, &1.id)) do
        [] ->
          Agent.update(config.store, fn store ->
            Map.update!(store, :profiles, &Enum.into(profiles, &1, fn p -> {p.id, p} end))
          end)

          reply(conn, %Pb.ImportProviderProfilesResponse{imported: true, profiles: profiles})

        conflicts ->
          diagnostics =
            for p <- conflicts,
                do: %Pb.ProviderProfileDiagnostic{
                  profile_id: p.id,
                  field: "id",
                  message: "provider profile #{p.id} already exists",
                  severity: "error"
                }

          reply(conn, %Pb.ImportProviderProfilesResponse{
            imported: false,
            diagnostics: diagnostics
          })
      end
    end

    defp unary(conn, "ListProviders", body, config) do
      request = Pb.ListProvidersRequest.decode(body)
      notify(config, "ListProviders", request)

      wanted =
        for pair <- String.split(request.label_selector, ",", trim: true), into: %{} do
          [k, v] = String.split(pair, "=", parts: 2)
          {k, v}
        end

      providers =
        for {name, entry} <- Agent.get(config.store, & &1.providers),
            Enum.all?(wanted, fn {k, v} -> entry.labels[k] == v end),
            do: %HalC2.OpenShell.Proto.Openshell.Datamodel.V1.Provider{
              metadata: %HalC2.OpenShell.Proto.Openshell.Datamodel.V1.ObjectMeta{
                name: name,
                labels: entry.labels
              },
              type: entry.type
            }

      reply(conn, %Pb.ListProvidersResponse{providers: providers})
    end

    # As the real one, with the provider's credentials left out.
    defp unary(conn, "GetProvider", body, config) do
      %{name: name} = Pb.GetProviderRequest.decode(body)
      notify(config, "GetProvider", %{name: name})

      case Agent.get(config.store, & &1.providers[name]) do
        nil ->
          error(conn, 5, "provider not found")

        entry ->
          reply(conn, %Pb.ProviderResponse{
            provider: %HalC2.OpenShell.Proto.Openshell.Datamodel.V1.Provider{
              metadata: %ObjectMeta{name: name, labels: entry.labels},
              type: entry.type
            }
          })
      end
    end

    defp unary(conn, "DeleteProvider", body, config) do
      request = Pb.DeleteProviderRequest.decode(body)
      mode = Agent.get(config.store, & &1[:delete_provider])

      outcome =
        case mode || config[:delete_provider] || :completed do
          :completed ->
            Agent.update(
              config.store,
              &Map.update!(&1, :providers, fn p -> Map.delete(p, request.name) end)
            )

            :DELETION_OUTCOME_COMPLETED

          :accepted ->
            :DELETION_OUTCOME_ACCEPTED

          :unspecified ->
            :DELETION_OUTCOME_UNSPECIFIED
        end

      # Told once the store has it, so what is waited on is there to read.
      notify(config, "DeleteProvider", request)
      reply(conn, %Pb.DeleteProviderResponse{outcome: outcome})
    end

    defp unary(conn, "GetSandbox", body, config) do
      %{name: name} = Pb.GetSandboxRequest.decode(body)
      notify(config, "GetSandbox", %{name: name})
      if hold = config[:get_sandbox], do: hold.()
      settle_deletion(config.store, name)

      case Agent.get(config.store, & &1.sandboxes[name]) do
        nil -> error(conn, 5, "sandbox not found")
        sandbox -> reply(conn, %Pb.SandboxResponse{sandbox: sandbox})
      end
    end

    defp unary(conn, "ListSandboxes", body, config) do
      request = Pb.ListSandboxesRequest.decode(body)
      notify(config, "ListSandboxes", request)

      wanted =
        for pair <- String.split(request.label_selector, ",", trim: true), into: %{} do
          [k, v] = String.split(pair, "=", parts: 2)
          {k, v}
        end

      # The fake ignores the selector's owner label when asked to, to show the MC
      # filters what it is given.
      wanted = if Map.get(config, :ignore_selector), do: %{}, else: wanted

      sandboxes =
        Agent.get(config.store, & &1.sandboxes)
        |> Map.values()
        |> Enum.filter(fn s -> Enum.all?(wanted, fn {k, v} -> s.metadata.labels[k] == v end) end)
        |> Enum.sort_by(& &1.metadata.name)

      reply(conn, %Pb.ListSandboxesResponse{sandboxes: sandboxes})
    end

    defp unary(conn, "DeleteSandbox", body, config) do
      refused =
        Agent.get_and_update(config.store, fn store ->
          left = Map.get(store, :refuse_delete, 0)
          {left > 0, Map.put(store, :refuse_delete, max(left - 1, 0))}
        end)

      if refused,
        do: error(conn, 9, "previous driver operation is still pending"),
        else: delete_sandbox(conn, body, config)
    end

    defp unary(conn, _method, _body, _config), do: error(conn, 12, "unimplemented")

    defp delete_sandbox(conn, body, config) do
      request = Pb.DeleteSandboxRequest.decode(body)
      mode = Map.get(config, :delete, :completed)
      if mode != :completed, do: notify(config, "DeleteSandbox", request)

      case mode do
        :completed ->
          Agent.update(config.store, fn store ->
            store
            |> Map.update!(:sandboxes, &Map.delete(&1, request.name))
            |> Map.update!(:policies, &Map.delete(&1, request.name))
          end)

          # Told once the store has it, so what is waited on is there to read.
          notify(config, "DeleteSandbox", request)

          reply(conn, %Pb.DeleteSandboxResponse{outcome: :DELETION_OUTCOME_COMPLETED})

        :unspecified ->
          reply(conn, %Pb.DeleteSandboxResponse{})

        # The gateway took the request; the sandbox goes after `n` more GetSandbox
        # calls (never, for `:never`).
        {:accepted, n} ->
          id = Agent.get(config.store, & &1.sandboxes[request.name].metadata.id)
          Agent.update(config.store, &put_in(&1, [:deleting, request.name], n))

          reply(conn, %Pb.DeleteSandboxResponse{
            outcome: :DELETION_OUTCOME_ACCEPTED,
            sandbox_id: id
          })

        # The old sandbox went at once and another one took its name.
        :replaced ->
          id = Agent.get(config.store, & &1.sandboxes[request.name].metadata.id)
          new = FakeOpenShell.sandbox(request.name, %{})
          new = put_in(new.metadata.id, "id-new-" <> request.name)
          Agent.update(config.store, &put_in(&1, [:sandboxes, request.name], new))

          reply(conn, %Pb.DeleteSandboxResponse{
            outcome: :DELETION_OUTCOME_ACCEPTED,
            sandbox_id: id
          })
      end
    end

    defp mounts(%{spec: %{template: %{driver_config: %Google.Protobuf.Struct{} = config}}}) do
      config |> Google.Protobuf.to_map() |> Map.values() |> Enum.flat_map(&(&1["mounts"] || []))
    end

    defp mounts(_request), do: []

    # As 0.1.7's supervisor, which adds the paths a process needs once the sandbox is up.
    defp baseline(%{filesystem: %{} = fs} = policy) do
      %{
        policy
        | filesystem: %{
            fs
            | read_only: Enum.uniq(fs.read_only ++ ~w(/var/log /proc /dev/urandom)),
              read_write: Enum.uniq(fs.read_write ++ ~w(/dev/null))
          }
      }
    end

    defp baseline(policy), do: policy

    # As 0.1.7's gateway, which adds an empty rule for each provider attached.
    defp provided(%{network_policies: rules} = policy, providers) do
      alias HalC2.OpenShell.Proto.Openshell.Sandbox.V1, as: SandboxPb

      added =
        Map.new(
          providers,
          &{"_provider_" <> &1, %SandboxPb.NetworkPolicyRule{name: "_provider_" <> &1}}
        )

      %{policy | network_policies: Map.merge(added, rules || %{})}
    end

    defp provided(policy, _providers), do: policy

    # As 0.1.7, the gateway keeps an MCP endpoint's versions sorted.
    defp kept(%{network_policies: rules} = policy) when is_map(rules) do
      sorted =
        Map.new(rules, fn {name, rule} ->
          {name,
           %{
             rule
             | endpoints:
                 Enum.map(rule.endpoints, fn
                   %{mcp: %{versions: versions} = mcp} = endpoint ->
                     %{endpoint | mcp: %{mcp | versions: Enum.sort(versions)}}

                   endpoint ->
                     endpoint
                 end)
           }}
        end)

      %{policy | network_policies: sorted}
    end

    defp kept(policy), do: policy

    # Whether the config the MC gives its gateway lets a caller send driver config.
    defp driver_config? do
      HalC2.OpenShell.Config.render(%{port: 1, driver: "podman", socket: "/dev/null"}) =~
        "allow_driver_config = true\n"
    end

    defp settle_deletion(store, name) do
      Agent.update(store, fn state ->
        case state.deleting[name] do
          nil ->
            state

          :never ->
            state

          n when n <= 1 ->
            %{
              update_in(state.sandboxes, &Map.delete(&1, name))
              | deleting: Map.delete(state.deleting, name)
            }

          n ->
            put_in(state, [:deleting, name], n - 1)
        end
      end)
    end

    # --- exec -----------------------------------------------------------------------

    defp exec(conn, config) do
      {conn, buffer, [first | rest]} = read_frames(conn, <<>>)
      %Pb.ExecSandboxInput{payload: {:start, start}} = Pb.ExecSandboxInput.decode(first)
      notify(config, "ExecSandboxInteractive", start)

      answer = answer(start.command, config)

      case Agent.get(config.store, & &1.sandboxes[start.sandbox]) do
        nil ->
          error(conn, 5, "sandbox not found")

        _ ->
          # An error goes in the response headers, so they wait for the command's end.
          conn =
            if answer == :ok,
              do:
                conn
                |> put_resp_header("content-type", "application/grpc")
                |> send_chunked(200),
              else: conn

          io = %{
            conn: conn,
            buffer: buffer,
            pending: rest,
            eof: false,
            taken: 0,
            max_input: config[:max_input],
            silent: answer != :ok
          }

          Process.put(:fake_io, io)
          # The sandbox's policy, for the proxy `HalC2.Test.FakeSandbox` puts in front of
          # what its agents send.
          Process.put(:fake_policy, Agent.get(config.store, & &1.policies[start.sandbox]))
          # A handler of three arguments also gets the start request (its workdir and
          # environment).
          try do
            case Map.get(config, :exec, &echo/2) do
              run when is_function(run, 3) -> run.(start.command, io_funs(), start)
              run -> run.(start.command, io_funs())
            end
          catch
            # More input than `:max_input`: the command was ended with 74.
            :throw, :input_refused -> :ok
          end

          conn = Process.get(:fake_io).conn

          case answer do
            :ok ->
              conn

            :ended ->
              conn |> put_resp_header("content-type", "application/grpc") |> send_chunked(200)

            broken when is_atom(broken) ->
              hang_up(broken, conn, config)

            {status, message} ->
              error(conn, status, message)
          end
      end
    end

    # A connection's socket goes with the process that holds it, and this one with its own.
    defp hang_up(answer, %{adapter: {_, %{transport: %{connection_pid: pid}}}}, config) do
      server = Agent.get(config.store, & &1.server)

      case answer do
        :closed ->
          :ok

        :refused ->
          :ok = ThousandIsland.suspend(server)

        :down ->
          {:ok, pids} = ThousandIsland.connection_pids(server)
          for other <- pids, other != pid, do: Process.exit(other, :kill)
      end

      Process.exit(pid, :kill)
      Process.sleep(:infinity)
    end

    # How the exec of `command` ends: `FakeOpenShell.answer_pieces/2` for a file's piece.
    defp answer(["sh", "-c", "cat >" <> _, "sh", _path], config) do
      Agent.get_and_update(config.store, fn store ->
        case store[:pieces] || [] do
          [answer | rest] -> {answer, Map.put(store, :pieces, rest)}
          [] -> {:ok, store}
        end
      end)
    end

    defp answer(_command, _config), do: :ok

    # The handler's view of the stream, kept in the process dictionary so the
    # `fn command, io` contract stays a plain function of its arguments.
    defp io_funs do
      %{
        read: fn -> read_input() end,
        stdout: fn data ->
          event(%Pb.ExecSandboxEvent{payload: {:stdout, %Pb.ExecSandboxStdout{data: data}}})
        end,
        stderr: fn data ->
          event(%Pb.ExecSandboxEvent{payload: {:stderr, %Pb.ExecSandboxStderr{data: data}}})
        end,
        exit: fn code ->
          event(%Pb.ExecSandboxEvent{payload: {:exit, %Pb.ExecSandboxExit{exit_code: code}}})
        end
      }
    end

    defp echo(_command, io) do
      case io.read.() do
        {:stdin, data} ->
          io.stdout.(data)
          echo(nil, io)

        :eof ->
          io.exit.(0)

        _other ->
          echo(nil, io)
      end
    end

    defp read_input do
      io = Process.get(:fake_io)

      case io do
        %{pending: [next | rest]} ->
          Process.put(:fake_io, %{io | pending: rest})
          %Pb.ExecSandboxInput{payload: payload} = Pb.ExecSandboxInput.decode(next)
          taken(payload)

        %{eof: true} ->
          :eof

        _ ->
          case read_frames(io.conn, io.buffer) do
            {conn, buffer, frames, :eof} ->
              Process.put(:fake_io, %{io | conn: conn, buffer: buffer, pending: frames, eof: true})

              if frames == [], do: :eof, else: read_input()

            {conn, buffer, frames} ->
              Process.put(:fake_io, %{io | conn: conn, buffer: buffer, pending: frames})
              read_input()
          end
      end
    end

    # Counts the command's stdin against `:max_input`; past it, the command ends with
    # exit status 74 and nothing on stderr, and its handler runs no further.
    defp taken({:stdin, data} = payload) do
      io = Process.get(:fake_io)
      io = %{io | taken: io.taken + byte_size(data)}
      Process.put(:fake_io, io)

      if io.max_input && io.taken > io.max_input do
        event(%Pb.ExecSandboxEvent{payload: {:exit, %Pb.ExecSandboxExit{exit_code: 74}}})
        throw(:input_refused)
      end

      payload
    end

    defp taken(payload), do: payload

    defp event(event) do
      io = Process.get(:fake_io)
      # A stream the client already reset is an error, as a write to a closed pipe.
      case !io.silent && chunk(io.conn, frame(Pb.ExecSandboxEvent.encode(event))) do
        false ->
          :ok

        {:ok, conn} ->
          Process.put(:fake_io, %{io | conn: conn})
          :ok

        error ->
          error
      end
    end

    # Reads until at least one whole gRPC message is buffered, or the request ends.
    # A command waits for its stdin as long as the stream lasts, however slow the
    # client is to send it; the stream's end stops this process.
    defp read_frames(conn, buffer) do
      case read_body(conn, length: 5, read_timeout: :infinity) do
        {:more, data, conn} ->
          case frames(buffer <> data) do
            {[], rest} -> read_frames(conn, rest)
            {frames, rest} -> {conn, rest, frames}
          end

        {:ok, data, conn} ->
          {frames, rest} = frames(buffer <> data)
          {conn, rest, frames, :eof}
      end
    end

    defp frames(<<0, size::32, message::binary-size(size), rest::binary>>) do
      {more, rest} = frames(rest)
      {[message | more], rest}
    end

    defp frames(rest), do: {[], rest}

    defp frame(message), do: [0, <<IO.iodata_length(message)::32>>, message]

    # --- responses ------------------------------------------------------------------

    defp reply(conn, %module{} = message) do
      conn
      |> put_resp_header("content-type", "application/grpc")
      |> send_resp(200, frame(module.encode(message)))
    end

    defp workspace(%{selection: {:workspace, name}}), do: name
    defp workspace(_scope), do: ""

    defp error(conn, status, message) do
      conn
      |> put_resp_header("content-type", "application/grpc")
      |> put_resp_header("grpc-status", Integer.to_string(status))
      |> put_resp_header("grpc-message", message)
      |> send_resp(200, "")
    end

    # How long the caller of a call it may wait long for waits, by its gRPC header.
    defp waits(conn, config, method) do
      if pid = Map.get(config, :notify),
        do: send(pid, {:openshell_timeout, method, get_req_header(conn, "grpc-timeout")})
    end

    defp notify(config, method, request) do
      if pid = Map.get(config, :notify), do: send(pid, {:openshell_request, method, request})
    end

    defp common_name(der) do
      {:OTPCertificate, {:OTPTBSCertificate, _, _, _, _, _, {:rdnSequence, rdns}, _, _, _, _}, _,
       _} =
        :public_key.pkix_decode_cert(der, :otp)

      Enum.find_value(List.flatten(rdns), "", fn
        {:AttributeTypeAndValue, {2, 5, 4, 3}, {_, name}} -> to_string(name)
        {:AttributeTypeAndValue, {2, 5, 4, 3}, name} when is_list(name) -> to_string(name)
        _ -> nil
      end)
    end
  end
end

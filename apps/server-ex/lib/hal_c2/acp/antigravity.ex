defmodule HalC2.Acp.Antigravity do
  @moduledoc """
  Google's Antigravity ACP agent (`agy_acp_server`), as `HalC2.Acp` runs it.

  The MC installs Google's published runtime itself (`HalC2.Acp.Antigravity.Installation`)
  under `<home>/tools/antigravity-acp/<platform>-<arch>`, unless an instance names its
  own executable (`binaryPath`, with its `localharness_external` helper beside it, or the
  `agy` CLI, whose own ACP server needs no helper).
  Every instance runs with a private Google profile under
  `<home>/providers/antigravity/<sha256(instance id)>`: the agent keeps its Google
  login there, and only the instance's configured sign-in method reaches it, never
  the MC's ambient Google variables.

  Signing in is `HalC2.Acp.Antigravity.Auth`. Once an instance's session opens, the
  account it used and its models are kept in the profile (`hal-c2-account.json`), so
  the provider list shows the account across MC restarts.

  Test seams (application env): `:antigravity_platform` (`{os, arch}`),
  `:antigravity_release` (a release map, or `:none`), `:antigravity_node`
  (the Node.js executable, or `false` for none), `:antigravity_setup_dir`
  (the workspace a model refresh checks in), and the timeouts
  `:antigravity_health_timeout_ms`, `:antigravity_model_refresh_timeout_ms`
  and `:antigravity_cancel_timeout_ms`.
  """

  alias HalC2.Acp.Antigravity.ReleaseInfo
  alias HalC2.Acp.Antigravity.SessionFiles
  alias HalC2.Acp.Antigravity.StartFailure
  alias HalC2.JsonRpc.Connection
  alias HalC2.ProviderCli

  @version "agy_acp_server_1.1.1"
  # Google's published builds (the ACP Registry's `antigravity-acp` entry).
  @releases %{
    {"darwin", "arm64"} => %{
      version: @version,
      url:
        "https://dl.google.com/agy-extensions/releases/macos/agy-acp-server-agy_acp_server_1.1.1-darwin-arm64.zip",
      sha256: "fdfa915652cdb7ba8085cc8fffed072cbe009251aa2c951aabdda07a8c28a189",
      archive_bytes: 316_014_828,
      executable: {"agy_acp_server.par", 802_163_856},
      harness: {"localharness_external", 116_766_704}
    },
    {"linux", "x64"} => %{
      version: @version,
      url:
        "https://dl.google.com/agy-extensions/releases/linux/agy-acp-server-agy_acp_server_1.1.1-linux-x86_64.zip",
      sha256: "38f62d01b32deb0907b3d39a71ec301fd36369f6ffd1cf262d4af385177f79df",
      archive_bytes: 681_969_407,
      executable: {"agy_acp_server.par", 1_880_360_328},
      harness: {"localharness_external", 128_966_920}
    },
    {"linux", "arm64"} => %{
      version: @version,
      url:
        "https://dl.google.com/agy-extensions/releases/linux/agy-acp-server-agy_acp_server_1.1.1-linux-arm64.zip",
      sha256: "ed69e64b308fcb123ab54bf3277bf9cb0d651064f885ea5aab0ff520c7175398",
      archive_bytes: 656_572_786,
      executable: {"agy_acp_server.par", 1_862_073_131},
      harness: {"localharness_external", 122_158_704}
    },
    {"win32", "x64"} => %{
      version: @version,
      url:
        "https://dl.google.com/agy-extensions/releases/windows/agy-acp-server-agy_acp_server_1.1.1-windows-x86_64.zip",
      sha256: "47cb50eef14f0a4655d78cfcfda869bcea7aaee5f9787e936bc2935ea612c3b8",
      archive_bytes: 468_238_392,
      executable: {"agy_acp_server.exe", 430_801_616},
      harness: {"localharness_external.exe", 130_971_800}
    },
    {"win32", "arm64"} => %{
      version: @version,
      url:
        "https://dl.google.com/agy-extensions/releases/windows/agy-acp-server-agy_acp_server_1.1.1-windows-arm64.zip",
      sha256: "35f4b1f47ba6a3fea7b0a3e30010df5ea73a64b4f0e7cf991cddc673ddfbcafc",
      archive_bytes: 468_521_191,
      executable: {"agy_acp_server.exe", 435_075_816},
      harness: {"localharness_external.exe", 122_455_704}
    }
  }

  @methods ~w(oauth-personal oauth-business gemini-api-key agent-platform)

  # Google variables the MC may carry that must not decide an instance's account.
  @removed_env ~w(GEMINI_API_KEY GOOGLE_API_KEY GOOGLE_APPLICATION_CREDENTIALS
    GOOGLE_CLOUD_PROJECT GOOGLE_CLOUD_LOCATION GOOGLE_CLOUD_QUOTA_PROJECT
    GOOGLE_GENAI_USE_VERTEXAI GCLOUD_PROJECT CLOUDSDK_CORE_PROJECT AGY_ACP_CCPA_PROJECT
    AGY_ACP_ENABLE_OAUTH GEMINI_HOME AGY_ACP_FORCE_FILE_STORAGE ANTIGRAVITY_HARNESS_PATH
    BROWSER PYTHONUNBUFFERED ELECTRON_RUN_AS_NODE)

  @doc "The line the agent prints when it wants a browser sign-in: on stderr from 1.1.1, stdout before."
  def auth_prefix, do: "Open the following link to authenticate the ACP server: "

  @doc "Why a normal launch stopped: the agent wants a sign-in only Settings runs."
  def sign_in_required, do: "Sign in to Antigravity in Settings before you continue."

  # The provider's message while an instance is signed out, and while its account was never
  # checked: an API key is connected, not signed in with (upstream #27759).
  defp sign_in_message(%{"label" => label}),
    do: "Connect with #{label} to use Antigravity and load models."

  defp sign_in_message(_access), do: "Sign in with Google to use Antigravity."

  defp unchecked_message(%{"label" => label}),
    do: "Antigravity is installed. Connect with #{label} to load models."

  defp unchecked_message(_access),
    do: "Antigravity is installed. Google account access is not checked yet."

  # --- platform and release -------------------------------------------------------

  @doc "This host's OS and CPU as `{\"linux\" | \"darwin\" | \"win32\", \"x64\" | \"arm64\"}`."
  def platform,
    do:
      Application.get_env(:hal_c2, :antigravity_platform) || HalC2.ProviderInstall.host_platform()

  @doc "Google's runtime for this host, or nil where Google publishes none."
  def release do
    case Application.get_env(:hal_c2, :antigravity_release) do
      :none -> nil
      %{} = release -> release
      nil -> @releases[platform()]
    end
  end

  @doc "The platform's name in messages, such as `darwin-x64`."
  def platform_name do
    {os, arch} = platform()
    "#{os}-#{arch}"
  end

  @doc "The executable and helper file names on this platform."
  def names do
    case platform() do
      {"win32", _} -> {"agy_acp_server.exe", "localharness_external.exe"}
      _ -> {"agy_acp_server.par", "localharness_external"}
    end
  end

  @doc "Where the managed runtime lives on this MC."
  def managed_dir,
    do:
      Path.join([
        HalC2.Paths.cache_dir(),
        "tools",
        "antigravity-acp",
        platform_name()
      ])

  def versions_dir, do: Path.join(managed_dir(), "versions")
  def active_path, do: Path.join(managed_dir(), "active.json")

  # --- resolving the executable ---------------------------------------------------

  @doc """
  The executable an instance runs: its `binaryPath` (the `agy` CLI, or a runtime with the
  helper beside it), else the first of the managed runtime and each `agy_acp_server.par`
  on PATH that is whole and did not die as it started (`failover/2`). `{:ok, %{executable,
  harness, version, source}}`, the CLI's `harness` nil, or `{:error, detail}`.

  None is checked by running it: each start of the runtime unpacks a gigabyte. The version
  is the install record's, else the one it reported when it last ran, else nil.
  """
  def resolve(binary_path) do
    with {:ok, %{version: nil} = found} <- locate(binary_path),
         do: {:ok, %{found | version: ReleaseInfo.version(found.executable)}}
  end

  defp locate(binary_path) do
    case trim(binary_path) do
      nil ->
        installed = installed()

        cond do
          found = Enum.find(installed, &(unusable(&1) == nil)) || List.first(installed) ->
            with {_path, {:error, _}} <- found,
                 do: {:error, "The managed Antigravity runtime is incomplete. Reinstall it."},
                 else: ({_path, found} -> found)

          release() ->
            {:error, not_installed()}

          true ->
            {:error,
             "Google does not publish an Antigravity runtime for #{platform_name()}. Use a supported environment or a custom executable."}
        end

      path ->
        path = HalC2.Paths.expand_home(path, HalC2.Paths.user_home())

        candidates =
          if String.contains?(path, "/"), do: [Path.expand(path)], else: path_candidates(path)

        case Enum.find_value(candidates, &(cli(&1) || external(&1, "override"))) do
          nil ->
            {:error,
             "The custom Antigravity executable or its localharness_external sibling is missing or not executable."}

          found ->
            {:ok, found}
        end
    end
  end

  # The Antigravity app brings the `agy` CLI but not the runtime HAL-C2 installs, so with
  # the CLI there the message says which of them is missing.
  defp not_installed do
    if Enum.any?(path_candidates("agy"), &cli/1),
      do:
        "Antigravity's ACP runtime is missing in this environment. Install it from this environment's provider settings. The Antigravity app, IDE and CLI are separate installations.",
      else: "Antigravity is not installed or its executable could not be found."
  end

  # `{path, {:ok, found} | {:error, reason}}` of the managed runtime, when there is one,
  # and of each on the PATH.
  defp installed do
    {exe, _harness} = names()

    managed =
      if File.exists?(active_path()) do
        with {:ok, %{"releaseId" => id}} when is_binary(id) <- read_json(active_path()),
             {:ok, found} <- completed(id) do
          [{found.executable, {:ok, found}}]
        else
          _ -> [{managed_dir(), {:error, "is incomplete"}}]
        end
      else
        []
      end

    managed ++
      for path <- path_candidates(exe), found = external(path, "path"), do: {path, {:ok, found}}
  end

  defp unusable({_path, {:error, reason}}), do: reason
  defp unusable({path, {:ok, _found}}), do: ProviderCli.failure(path)

  @doc "As `HalC2.ProviderCli.starting/2`, for the runtime `command` starts."
  @spec starting(String.t(), [String.t()]) :: ProviderCli.start() | nil
  def starting(instance, command) do
    {exe, _harness} = names()

    with nil <- config(instance)["binaryPath"],
         path when path != nil <- Enum.find(command, &(Path.basename(&1) == exe)) do
      %{cli: path, id: ProviderCli.identity(path)}
    else
      _ -> nil
    end
  end

  @doc "As `HalC2.ProviderCli.failover/2`, for a runtime."
  @spec failover(ProviderCli.start() | nil, term) :: :next | :none
  def failover(nil, _reason), do: :none

  def failover(started, reason) do
    with true <- ProviderCli.pass_over(started, reason),
         {:ok, %{executable: next}} <- resolve(nil),
         nil <- ProviderCli.failure(next) do
      :next
    else
      _ -> :none
    end
  end

  @doc "The contract's `ServerProvider.binary` for `instance`, or nil without a runtime."
  @spec binary(String.t()) :: map | nil
  def binary(instance) do
    path = config(instance)["binaryPath"]

    with {:ok, %{executable: exe}} <- resolve(path) do
      skipped =
        if path == nil,
          do: Enum.take_while(installed(), fn {path, _} -> path != exe end),
          else: []

      ProviderCli.binary(exe, for(copy <- skipped, do: {elem(copy, 0), unusable(copy)}))
    else
      _ -> nil
    end
  end

  # Each place on the PATH `name` could be; Windows runs `agy` as `agy.exe`.
  defp path_candidates(name) do
    windows? = elem(platform(), 0) == "win32" and Path.extname(name) == ""
    names = if windows?, do: [name <> ".exe", name], else: [name]

    for dir <- ProviderCli.path_dirs(), name <- names, do: Path.join(dir, name)
  end

  # The `agy` CLI, which is its own ACP server, by its name or that of the file it links to.
  # It runs under the name it was found by: a version manager's shim is a link to the
  # manager, which starts the tool it was called as.
  defp cli(candidate) do
    if executable?(candidate) and
         Enum.any?([candidate, ProviderCli.real_path(candidate)], &cli_name?/1),
       do: %{executable: candidate, harness: nil, version: nil, source: "override", dir: nil}
  end

  defp cli_name?(path), do: Path.basename(path) =~ ~r/\A(?:agy|antigravity)(?:\.exe)?\z/i

  @doc """
  Keeps the version instance `id`'s runtime answered `initialize` with, and shows it: a
  status check finds a custom executable's nowhere else (`HalC2.Acp.Antigravity.ReleaseInfo`).
  """
  @spec started(String.t(), map) :: String.t() | nil
  def started(id, init) do
    with {:ok, found} <- resolve(config(id)["binaryPath"]) do
      version = ReleaseInfo.record(found.executable, init)
      if found.version == nil and version != nil, do: HalC2.Settings.notify_providers()
      found.version || version
    else
      _ -> nil
    end
  end

  @doc "The `clientInfo` HAL-C2 names itself with to instance `id`'s runtime."
  @spec client_info(String.t()) :: map
  def client_info(id) do
    case resolve(config(id)["binaryPath"]) do
      {:ok, found} -> ReleaseInfo.client(found.version)
      _ -> ReleaseInfo.client(nil)
    end
  end

  @doc "Whether an instance runs the `agy` CLI instead of a runtime of Google's."
  @spec cli?(String.t()) :: boolean
  def cli?(instance), do: match?({:ok, %{harness: nil}}, resolve(config(instance)["binaryPath"]))

  defp external(candidate, source) do
    {_exe, harness} = names()

    if executable?(candidate) and executable?(Path.join(Path.dirname(candidate), harness)) do
      %{
        executable: candidate,
        harness: Path.join(Path.dirname(candidate), harness),
        version: nil,
        source: source,
        dir: nil
      }
    end
  end

  @doc "A completed managed release: its record matches the files beside it."
  def completed(release_id) do
    {exe, harness} = names()
    dir = Path.join(versions_dir(), release_id)

    with {:ok, record} <- read_json(Path.join(dir, ".install-complete.json")),
         %{
           "releaseId" => ^release_id,
           "version" => version,
           "executable" => %{"name" => ^exe, "bytes" => exe_bytes},
           "harness" => %{"name" => ^harness, "bytes" => harness_bytes}
         }
         when is_binary(version) and is_integer(exe_bytes) and exe_bytes > 0 and
                is_integer(harness_bytes) and harness_bytes > 0 <- record,
         true <- executable?(Path.join(dir, exe), exe_bytes),
         true <- executable?(Path.join(dir, harness), harness_bytes) do
      {:ok,
       %{
         executable: Path.join(dir, exe),
         harness: Path.join(dir, harness),
         version: version,
         source: "managed",
         dir: dir
       }}
    else
      _ -> {:error, "The managed Antigravity runtime is incomplete. Reinstall it."}
    end
  end

  @doc "Whether `path` is an executable regular file (of `bytes`, when given)."
  defdelegate executable?(path, bytes \\ nil), to: HalC2.ProviderInstall

  defp read_json(path) do
    with {:ok, body} <- File.read(path),
         {:ok, value} <- JSON.decode(body),
         do: {:ok, value}
  end

  # --- instance configuration -----------------------------------------------------

  @doc """
  An instance's Antigravity settings: `authMethod` (default `oauth-personal`),
  `apiKey`, `gcpProject`, `gcpLocation` and `binaryPath`, from its
  `providerInstances` config, or `providers.antigravity` for the built-in one.
  """
  def config(instance, settings \\ HalC2.Settings.settings()) do
    entry = (settings["providerInstances"] || %{})[instance]

    {scope, raw} =
      case entry do
        %{"config" => %{} = config} ->
          {{:instance, instance}, config}

        _ ->
          {{:provider, "antigravity"}, get_in(settings, ["providers", "antigravity"]) || %{}}
      end

    method = raw["authMethod"]

    %{
      "authMethod" => if(method in @methods, do: method, else: "oauth-personal"),
      # Until a key kept in a secret provider is read the instance shows why
      # (`HalC2.Environment.providers/0`).
      "apiKey" => trim(HalC2.ProviderSecrets.setting(scope, "apiKey", raw["apiKey"])),
      "gcpProject" => trim(raw["gcpProject"]),
      "gcpLocation" => trim(raw["gcpLocation"]),
      "binaryPath" => trim(raw["binaryPath"])
    }
  end

  @doc "What a sign-in method still needs from the settings, or nil."
  def config_issue(%{"authMethod" => "oauth-business"} = c) do
    if c["gcpProject"] && c["gcpLocation"],
      do: nil,
      else:
        "Gemini Enterprise needs a GCP project and location in the Antigravity provider settings."
  end

  def config_issue(%{"authMethod" => "gemini-api-key"} = c),
    do:
      if(c["apiKey"],
        do: nil,
        else: "Enter a Gemini API key in the Antigravity provider settings."
      )

  def config_issue(%{"authMethod" => "agent-platform"} = c) do
    if c["apiKey"] || (c["gcpProject"] && c["gcpLocation"]),
      do: nil,
      else:
        "Agent Platform needs an API key, or a GCP project and location, in the Antigravity provider settings."
  end

  def config_issue(_config), do: nil

  @doc "A sign-in method's name as the provider shows it."
  def label("oauth-business"), do: "Gemini Enterprise"
  def label("gemini-api-key"), do: "Gemini API key"
  def label("agent-platform"), do: "Agent Platform"
  def label(_method), do: "Google account"

  @doc "Whether a method signs in through Google's page in a browser."
  def browser?(method), do: method in ~w(oauth-personal oauth-business)

  # --- the profile ----------------------------------------------------------------

  @doc "An instance's private Google profile (the agent's `GEMINI_HOME`)."
  def profile(instance) do
    hash = :crypto.hash(:sha256, instance) |> Base.encode16(case: :lower)
    Path.join([HalC2.Paths.data_dir(), "providers", "antigravity", hash])
  end

  @doc "The agent's saved Google login in a profile."
  def token_path(instance),
    do: Path.join([profile(instance), "antigravity-acp", "acp_token.json"])

  # Sign-in runs its browser helper on Node.js, as upstream's does; without it
  # a session cannot be prepared at all.
  defp require_node do
    found =
      case Application.get_env(:hal_c2, :antigravity_node, :find) do
        :find -> HalC2.Executable.find("node")
        false -> nil
        path -> path
      end

    if found,
      do: :ok,
      else:
        {:error,
         "Antigravity sign-in requires Node.js. Install Node.js and make sure node is on PATH, then retry."}
  end

  # Owner-only directories, this process's runtime temp directory, the user's
  # skill folders linked in, and the method's `settings.json`, which never
  # holds a key. Each step that can fail names itself.
  defp prepare_profile(instance, config) do
    acp = Path.join(profile(instance), "antigravity-acp")

    with {:ok, tmp} <- SessionFiles.runtime_dir(profile(instance)) do
      for dir <- [profile(instance), acp, SessionFiles.temp_dir(profile(instance))],
          do: File.chmod(dir, 0o700)

      gcp =
        %{"project" => config["gcpProject"], "location" => config["gcpLocation"]}
        |> Map.reject(fn {_k, v} -> v == nil end)

      settings =
        %{"auth" => %{"type" => config["authMethod"]}}
        |> then(&if(gcp == %{}, do: &1, else: Map.put(&1, "gcp", gcp)))

      case File.write(Path.join(acp, "settings.json"), JSON.encode!(settings) <> "\n") do
        :ok ->
          link_user_skills(profile(instance))
          {:ok, tmp}

        _ ->
          SessionFiles.release(tmp)
          {:error, "Could not prepare the Antigravity provider status."}
      end
    end
  end

  # The agent resolves its user skill folders under its profile, so they link
  # back to the user's own `~/.gemini`. Only to a folder that is there: the agent does
  # not start on a link to nothing, so one whose folder has gone is taken away. A folder
  # made later is linked at the next start. The profile is HAL-C2's own folder.
  # sobelow_skip ["Traversal.FileModule"]
  defp link_user_skills(profile) do
    home = System.get_env("HOME") || System.user_home() || "/nonexistent"

    for rel <- [["config", "skills"], ["antigravity-cli", "skills"]] do
      link = Path.join([profile | rel])
      target = Path.join([home, ".gemini" | rel])

      case {File.dir?(target), File.lstat(link)} do
        {true, {:error, _}} ->
          File.mkdir_p(Path.dirname(link))
          File.ln_s(target, link)

        {false, {:ok, %File.Stat{type: :symlink}}} ->
          if File.read_link(link) == {:ok, target}, do: File.rm(link)

        _ ->
          :ok
      end
    end

    :ok
  rescue
    _ -> :ok
  end

  @doc """
  The command and environment that start an instance's agent: the resolved
  executable with its profile, and only the configured method's credential.
  Exile adds the MC's own environment, so the Google variables the MC carries
  are removed with `env -u` first. `review: true` leaves out the credential and the
  `env -u`: a review sandbox clears that environment itself and sets its gateway's key.
  `config:` is the instance's settings (`config/2`) where the caller has read them, so the
  program and the credential are those it goes on with.
  """
  def command(instance, extra_env \\ [], opts \\ []) do
    review? = opts[:review] == true
    config = opts[:config] || config(instance)

    with {:ok, found} <- resolve(config["binaryPath"]),
         :ok <- require_node(),
         {:ok, tmp} <- prepare_profile(instance, config) do
      credential =
        case config do
          _ when review? ->
            []

          %{"authMethod" => "gemini-api-key", "apiKey" => key} when is_binary(key) ->
            [{"GEMINI_API_KEY", key}]

          %{"authMethod" => "agent-platform", "apiKey" => key} when is_binary(key) ->
            [{"GOOGLE_API_KEY", key}]

          _ ->
            []
        end

      env =
        credential ++
          [
            {"GEMINI_HOME", profile(instance)},
            {"AGY_ACP_FORCE_FILE_STORAGE", "1"},
            # A launched session never opens a browser; sign-in runs from Settings.
            {"BROWSER", "true"},
            {"PYTHONUNBUFFERED", "1"},
            {"ELECTRON_RUN_AS_NODE", "1"},
            {"TMPDIR", tmp}
          ] ++
          if(found.harness, do: [{"ANTIGRAVITY_HARNESS_PATH", found.harness}], else: []) ++
          crashpad_env() ++ extra_env

      set = MapSet.new(env, &elem(&1, 0))
      unset = for key <- @removed_env, not MapSet.member?(set, key), do: ["-u", key]

      args =
        cond do
          found.harness == nil -> ["acp"]
          elem(platform(), 0) == "linux" -> ["--uid="]
          true -> []
        end

      # A review's sandbox clears what the MC inherited itself, and sets the key of its
      # own gateway, which `env -u` would take away again.
      cleared =
        if review?, do: [], else: [HalC2.Executable.find("env") | List.flatten(unset)]

      {:ok, cleared ++ [found.executable | args], env}
    end
  end

  @doc """
  The Chromium crash reporter pipe the MC inherited, as `{name, ""}` (which the spawn
  unsets) for each spelling: a stale one an installer left on Windows fails the
  runtime's start (upstream #26374), and Windows matches the name in any case.
  """
  def crashpad_env do
    for {name, _value} <- System.get_env(),
        String.upcase(name) == "CHROME_CRASHPAD_PIPE_NAME",
        do: {name, ""}
  end

  # --- the saved account ----------------------------------------------------------

  defp account_path(instance), do: Path.join(profile(instance), "hal-c2-account.json")

  @doc "The account an instance last opened a session with, for its current method."
  def account(instance) do
    method = config(instance)["authMethod"]

    case read_json(account_path(instance)) do
      {:ok, %{"type" => ^method} = account} -> account
      _ -> nil
    end
  end

  @doc "Records the account and models an opened session showed."
  def put_account(instance, models) do
    method = config(instance)["authMethod"]
    File.mkdir_p!(profile(instance))

    File.write!(
      account_path(instance),
      JSON.encode!(%{"type" => method, "label" => label(method), "models" => models})
    )

    HalC2.Acp.forget(instance)
    HalC2.Settings.notify_providers()
  end

  @doc "Forgets an instance's account (signed out, or the agent asked for a sign-in)."
  def drop_account(instance) do
    File.rm(account_path(instance))
    HalC2.Acp.put_unauthenticated(instance)
  end

  # --- the provider entry ---------------------------------------------------------

  # The runtime can list two models under one name (upstream #26928): each later one reads
  # with its id, so a picker tells them apart. The saved account keeps the names as reported.
  defp told_apart(models) do
    {models, _names} =
      Enum.map_reduce(models, MapSet.new(), fn %{"name" => name} = model, names ->
        shown = if name in names, do: "#{name} (#{model["slug"]})", else: name
        {%{model | "name" => shown}, MapSet.put(names, name)}
      end)

    models
  end

  @doc "The Antigravity parts of an instance's provider entry (`HalC2.Acp.entry/1`)."
  def entry_fields(entry, id) do
    config = config(id)
    account = account(id)
    runtime = resolve(config["binaryPath"])

    # What an instance that uses an API key says of its access before and after it connected.
    method = config["authMethod"]
    access = if browser?(method), do: %{}, else: %{"type" => method, "label" => label(method)}
    entry = Map.update!(entry, "auth", &Map.merge(&1, access))

    # Off on this MC and for every project.
    off? = entry["status"] == "disabled"

    # What is on disk now, so a session that learned the version shows it at once.
    version = with {:ok, found} <- runtime, do: found.version, else: (_ -> nil)

    entry =
      Map.merge(entry, %{
        "version" => version || entry["version"],
        "displayName" => entry["displayName"] || "Antigravity",
        "supportsConversationRollback" => false,
        "supportsTextGeneration" => false,
        "setup" => %{"canAuthenticate" => true, "canInstall" => true},
        "workspaceSnapshots" => workspaces(id)
      })

    cond do
      not entry["enabled"] ->
        entry =
          Map.merge(entry, %{
            # Disabled is not checked, but the runtime is either on this machine or it is not.
            "installed" => match?({:ok, _}, runtime),
            "status" => "disabled",
            "message" => "Antigravity is disabled in HAL-C2 settings."
          })

        # The saved sign-in may have changed since, and nothing checks it (upstream
        # #16772). A project that turned Antigravity on still picks from its models.
        if off?,
          do:
            Map.merge(entry, %{
              "models" => [],
              "auth" => Map.put(entry["auth"], "status", "unknown")
            }),
          else: Map.put(entry, "models", told_apart((account || %{})["models"] || []))

      match?({:error, _}, runtime) ->
        {:error, detail} = runtime

        Map.merge(entry, %{
          "installed" => false,
          "status" => "error",
          "models" => [],
          "message" => detail,
          "auth" => Map.put(entry["auth"], "status", "unknown")
        })

      failure = :persistent_term.get({HalC2.Acp, id, :error}, nil) ->
        Map.merge(entry, %{"status" => "error", "message" => failure, "models" => []})

      account && not :persistent_term.get({HalC2.Acp, id, :unauthenticated}, false) ->
        entry
        |> Map.merge(%{"status" => "ready", "models" => told_apart(account["models"] || [])})
        |> Map.delete("message")
        |> Map.update!(
          "auth",
          &Map.merge(&1, %{
            "status" => "authenticated",
            "type" => account["type"],
            "label" => account["label"]
          })
        )

      :persistent_term.get({HalC2.Acp, id, :unauthenticated}, false) ->
        Map.merge(entry, %{
          "status" => "warning",
          "models" => [],
          "message" => sign_in_message(access),
          "auth" => Map.put(entry["auth"], "status", "unauthenticated")
        })

      true ->
        Map.merge(entry, %{
          "status" => "warning",
          "models" => [],
          "message" =>
            if(:persistent_term.get({HalC2.Acp, id, :models}, nil) == nil,
              do: "Checking Antigravity availability.",
              else: config_issue(config) || unchecked_message(access)
            ),
          "auth" => Map.put(entry["auth"], "status", "unknown")
        })
    end
  end

  # --- timeouts and the preferred model ------------------------------------------

  @doc "How long a health check of `instance` waits for the runtime, in milliseconds."
  def health_timeout(instance) do
    default = Application.get_env(:hal_c2, :antigravity_health_timeout_ms, 90_000)
    HalC2.ProbeTimeout.ms("antigravity", instance, default)
  end

  @doc "How long a model refresh waits for the runtime, in milliseconds."
  def model_refresh_timeout,
    do: Application.get_env(:hal_c2, :antigravity_model_refresh_timeout_ms, 90_000)

  @doc "How long a stopped turn's process is given to confirm before it is stopped."
  def cancel_timeout, do: Application.get_env(:hal_c2, :antigravity_cancel_timeout_ms, 15_000)

  @doc "How long a turn may send nothing while it waits on nothing, in milliseconds."
  def silence_timeout,
    do: Application.get_env(:hal_c2, :antigravity_silence_timeout_ms, 15 * 60_000)

  @doc "The model HAL-C2 ships as Antigravity's default (the manifest's chat default)."
  def preferred_model do
    case HalC2.ModelManifest.catalog("antigravity") do
      %{} = catalog -> get_in(catalog, ["defaults", "chat"])
      _ -> nil
    end
  end

  # --- refreshing the account's models --------------------------------------------

  @doc """
  Reads the account's models again in a disposable session, as upstream's
  model refresh does: `:ok` with the new list recorded, or `{:error, detail}`
  leaving the previous list unchanged.
  """
  def refresh_models(instance) do
    config = config(instance)
    method = config["authMethod"]

    cond do
      issue = config_issue(config) ->
        {:error, issue}

      browser?(method) and not File.exists?(token_path(instance)) ->
        {:error, "Sign in to Antigravity in provider settings before refreshing models."}

      true ->
        case setup_workspace() do
          {:ok, cwd} -> refresh_in(instance, config, cwd)
          {:error, _} = error -> error
        end
    end
  end

  # The workspace is chosen here, and the session reports its runtime
  # directory and session id as it makes them, so a task killed at the
  # deadline is still cleaned up: its own `after` block never runs.
  defp refresh_in(instance, config, cwd) do
    saved = File.read(account_path(instance))
    caller = self()
    task = Task.async(fn -> refresh_session(instance, config, cwd, caller) end)

    result =
      case Task.yield(task, model_refresh_timeout()) || Task.shutdown(task, :brutal_kill) do
        {:ok, result} ->
          result

        {:exit, _} ->
          {:error, could_not_refresh()}

        nil ->
          {:error,
           "Antigravity model refresh timed out. Try again or check #{access_of(config["authMethod"])}."}
      end

    # Drained on every path: a finished session already cleaned up after
    # itself, and its reports must not sit in the caller's mailbox.
    {tmp, session} = collect_refresh(nil, nil)

    if result != :ok do
      clean_refresh(instance, cwd, tmp, session)
      restore_account(instance, saved)
    end

    result
  end

  defp clean_refresh(instance, cwd, tmp, session) do
    SessionFiles.remove_session_files(profile(instance), session, cwd)
    SessionFiles.release(tmp)
    File.rm_rf(cwd)
  end

  defp collect_refresh(tmp, session) do
    receive do
      {:antigravity_refresh, :tmp, dir} -> collect_refresh(dir, session)
      {:antigravity_refresh, :session, id} -> collect_refresh(tmp, id)
    after
      0 -> {tmp, session}
    end
  end

  # What lets an instance in, as the user would look for it.
  defp access_of("gemini-api-key"), do: "the API key in provider settings"
  defp access_of("agent-platform"), do: "the API key or GCP project in provider settings"
  defp access_of(_browser), do: "Google sign-in"

  defp could_not_refresh,
    do: "Could not refresh Antigravity models. The previous model list is unchanged."

  # A failed refresh changes nothing the list shows, even where trying it
  # learned the login had gone.
  defp restore_account(instance, {:ok, body}) do
    File.write(account_path(instance), body)
    HalC2.Acp.forget(instance)
    HalC2.PersistentTerm.put({HalC2.Acp, instance, :models}, [])
  end

  defp restore_account(_instance, _saved), do: :ok

  # A runtime that dies stops its connection with how it ended and what it printed;
  # this task traps that, so the refresh fails in those words rather than crashing.
  defp refresh_session(instance, config, cwd, caller) do
    Process.flag(:trap_exit, true)

    try do
      with {:ok, command, env} <- command(instance, [], config: config),
           _ <- Process.put(:antigravity_refresh_tmp, tmp_of(env)),
           _ <- send(caller, {:antigravity_refresh, :tmp, tmp_of(env)}),
           {:ok, conn} <-
             Connection.start_link(
               cmd: command,
               handler: self(),
               cd: cwd,
               env: env,
               dialect: :v2,
               stderr_prefix: auth_prefix(),
               program: HalC2.Acp.program(instance),
               stderr_tail: true
             ),
           _ <- Process.put(:antigravity_refresh_conn, conn),
           {:ok, _init} <-
             refresh_call(conn, "initialize", HalC2.Acp.initialize_params(instance)),
           :ok <- refresh_authenticate(conn, instance, config),
           {:ok, %{} = session} <-
             refresh_call(conn, "session/new", %{"cwd" => cwd, "mcpServers" => []}) do
        Process.put(:antigravity_refresh_session, session["sessionId"])
        send(caller, {:antigravity_refresh, :session, session["sessionId"]})
        put_account(instance, HalC2.Acp.Antigravity.Session.models(conn, session))
        :ok
      else
        {:error, detail} when is_binary(detail) -> {:error, detail}
        {:error, reason} -> {:error, refresh_failed(reason)}
      end
    after
      if conn = Process.get(:antigravity_refresh_conn), do: Connection.stop(conn)

      SessionFiles.remove_session_files(
        profile(instance),
        Process.get(:antigravity_refresh_session),
        cwd
      )

      SessionFiles.release(Process.get(:antigravity_refresh_tmp))
      File.rm_rf(cwd)
    end
  end

  defp refresh_failed(reason) do
    case StartFailure.explain(reason) do
      nil -> HalC2.Acp.Auth.last_words(could_not_refresh(), reason)
      said -> could_not_refresh() <> " " <> said
    end
  end

  # A runtime that dies as a call is sent stops its connection before the call reaches it.
  defp refresh_call(conn, method, params) do
    Connection.call(conn, method, params, 60_000)
  catch
    :exit, reason -> Connection.gone(conn, reason)
  end

  defp refresh_authenticate(conn, instance, _config) do
    case HalC2.Acp.Antigravity.Session.authenticate(conn, instance) do
      :ok ->
        :ok

      {:error, %{"ended" => true}} = ended ->
        ended

      {:error, message} ->
        cond do
          message == sign_in_required() ->
            {:error, "Sign in to Antigravity in provider settings before refreshing models."}

          StartFailure.known?(message) ->
            {:error, could_not_refresh() <> " " <> message}

          true ->
            {:error, could_not_refresh()}
        end
    end
  end

  defp tmp_of(env) do
    case List.keyfind(env, "TMPDIR", 0) do
      {"TMPDIR", dir} -> dir
      _ -> nil
    end
  end

  @doc "The `TMPDIR` a command's environment carries, for releasing it when its process ends."
  def runtime_tmp(env) when is_list(env), do: tmp_of(env)
  def runtime_tmp(_env), do: nil

  # The folder a disposable check runs in, made for it and removed with it.
  defp setup_workspace do
    dir =
      Application.get_env(:hal_c2, :antigravity_setup_dir) ||
        HalC2.Scratch.path("hal-c2-antigravity-setup")

    case File.mkdir_p(dir) do
      :ok -> {:ok, dir}
      _ -> {:error, "Could not create an Antigravity setup workspace."}
    end
  end

  # --- sessions -------------------------------------------------------------------

  @doc "The pids of an instance's running thread sessions."
  def sessions(instance) do
    Registry.select(HalC2.Acp.Registry, [{{:_, :"$1", :"$2"}, [], [{{:"$1", :"$2"}}]}])
    |> Enum.flat_map(fn {pid, value} -> if value == instance, do: [pid], else: [] end)
  catch
    _, _ -> []
  end

  @doc "Stops an instance's sessions (a thread's next message starts a new one)."
  def stop_sessions(instance, except \\ nil) do
    for pid <- sessions(instance), pid != except do
      try do
        GenServer.call(pid, :close, 15_000)
      catch
        :exit, _ -> :ok
      end
    end

    :ok
  end

  # --- workspaces and skills ------------------------------------------------------

  defp workspaces(id) do
    for {cwd, snapshot} <- :persistent_term.get({HalC2.Acp, id, :workspaces}, %{}),
        do: Map.put(snapshot, "cwd", cwd)
  end

  @doc """
  Reads the skills Antigravity offers in `cwd` and keeps them on the entry:
  `:ok`, or `{:error, detail}` with no snapshot kept, so a failed read never
  leaves a partial skill list behind.
  """
  def refresh_workspace(id, cwd) do
    case skills(cwd) do
      {:ok, found} ->
        snapshot = %{
          "checkedAt" => HalC2.Orchestration.Entities.now(),
          "slashCommands" => [],
          "skills" => found
        }

        workspaces = :persistent_term.get({HalC2.Acp, id, :workspaces}, %{})
        HalC2.PersistentTerm.put({HalC2.Acp, id, :workspaces}, Map.put(workspaces, cwd, snapshot))
        HalC2.Settings.notify_providers()
        :ok

      {:error, _detail} = error ->
        error
    end
  end

  # The scan's budget, as upstream's `AntigravitySkills.ts` keeps it: a skill
  # header over 1 MB, over 8 MB of skill files read, or over 10,000 folder entries
  # stops the whole search instead of cutting it short.
  @skill_file_bytes 1_000_000
  @skill_scan_bytes 8_000_000
  @skill_scan_entries 10_000
  @skill_chunk 1024

  @doc """
  The skills the agent loads in `cwd`, in its own order: the first skill of a
  name wins across `~/.gemini/config/skills`, `.gemini/skills`,
  `~/.gemini/antigravity-cli/skills`, `.agents/skills` and `.agent/skills`;
  `~/.agents/skills` is not read. A folder holds its own skill or skills one
  folder below it, no deeper. `{:ok, skills}` or `{:error, detail}` naming
  where reading failed.
  """
  def skills(cwd, home \\ System.get_env("HOME") || System.user_home()) do
    gemini = Path.join(home || "/nonexistent", ".gemini")

    roots = [
      {Path.join([gemini, "config", "skills"]), "user"},
      {Path.join([cwd, ".gemini", "skills"]), "project"},
      {Path.join([gemini, "antigravity-cli", "skills"]), "user"},
      {Path.join([cwd, ".agents", "skills"]), "project"},
      {Path.join([cwd, ".agent", "skills"]), "project"}
    ]

    budget = %{bytes: @skill_scan_bytes, entries: @skill_scan_entries}

    case Enum.reduce_while(roots, {:ok, budget, %{}}, fn {dir, scope}, {:ok, budget, found} ->
           case scan(dir, scope, true, budget, found) do
             {:ok, budget, found} -> {:cont, {:ok, budget, found}}
             {:error, _} = error -> {:halt, error}
           end
         end) do
      {:ok, _budget, found} -> {:ok, found |> Map.values() |> Enum.sort_by(& &1["name"])}
      {:error, _} = error -> error
    end
  end

  defp scan(dir, scope, children?, budget, found) do
    case File.ls(dir) do
      {:ok, entries} ->
        if length(entries) > budget.entries do
          scan_limit(dir)
        else
          budget = %{budget | entries: budget.entries - length(entries)}
          entries = Enum.sort(entries)

          case Enum.find(entries, &(String.downcase(&1) == "skill.md")) do
            nil when children? ->
              Enum.reduce_while(entries, {:ok, budget, found}, fn entry, {:ok, budget, found} ->
                case scan(Path.join(dir, entry), scope, false, budget, found) do
                  {:ok, budget, found} -> {:cont, {:ok, budget, found}}
                  {:error, _} = error -> {:halt, error}
                end
              end)

            nil ->
              {:ok, budget, found}

            file ->
              read_skill(Path.join(dir, file), dir, scope, budget, found)
          end
        end

      {:error, reason} when reason in [:enoent, :enotdir] ->
        {:ok, budget, found}

      {:error, _reason} ->
        {:error, "Antigravity could not read skills at '#{dir}'."}
    end
  end

  # Only the header is read, and only what was read counts: a long body costs nothing.
  defp read_skill(path, dir, scope, budget, found) do
    limit = min(@skill_file_bytes, budget.bytes)

    case read_header(path, limit) do
      {:ok, body} ->
        budget = %{budget | bytes: budget.bytes - byte_size(body)}

        found =
          with %{"name" => name} = skill <- frontmatter(body, Path.basename(dir)),
               false <- Map.has_key?(found, name) do
            Map.put(
              found,
              name,
              Map.merge(skill, %{"path" => path, "scope" => scope, "enabled" => true})
            )
          else
            _ -> found
          end

        {:ok, budget, found}

      {:error, :too_big} ->
        scan_limit(path)

      {:error, reason} when reason in [:enoent, :not_regular] ->
        {:ok, budget, found}

      _ ->
        {:error, "Antigravity could not read skills at '#{path}'."}
    end
  end

  # The start of the file at `path`, up to the chunk its header ends in; the whole file
  # when it has none. What is no file is not opened, as `HalC2.Paths.read_regular/3` does.
  # Callers name a skill file the agent itself would load.
  # sobelow_skip ["Traversal.FileModule"]
  defp read_header(path, limit) do
    with {:ok, %File.Stat{type: :regular}} <- File.stat(path),
         {:ok, read} <- File.open(path, [:read, :binary], &header(&1, "", limit)) do
      read
    else
      {:ok, _} -> {:error, :not_regular}
      {:error, _} = error -> error
    end
  end

  defp header(file, body, limit) do
    # Twice as much each time, so a long file without a header is not searched over and over.
    more = min(max(@skill_chunk, byte_size(body)), limit + 1 - byte_size(body))

    case IO.binread(file, more) do
      :eof ->
        {:ok, body}

      {:error, _} = error ->
        error

      more when byte_size(body) + byte_size(more) > limit ->
        {:error, :too_big}

      more ->
        if header?(body <> more), do: {:ok, body <> more}, else: header(file, body <> more, limit)
    end
  end

  defp header?(body), do: length(:binary.matches(body, "---")) >= 2

  defp scan_limit(path),
    do: {:error, "Antigravity skill discovery exceeded its scan limit at '#{path}'."}

  # A skill file's header block: `name` (its folder's name when it states
  # none) and `description`. A header that does not parse as those strings,
  # or a name with a space before or after it, describes no skill.
  defp frontmatter(body, folder) do
    case String.split(body, "---", parts: 3) do
      [_, yaml, _] ->
        case yaml_fields(yaml) do
          {:ok, fields} ->
            name = if fields["name"] in [nil, ""], do: folder, else: fields["name"]

            if name == "" or name != String.trim(name) do
              nil
            else
              %{"name" => name}
              |> then(
                &if(fields["description"] in [nil, ""],
                  do: &1,
                  else: Map.put(&1, "description", String.trim(fields["description"]))
                )
              )
            end

          :error ->
            nil
        end

      _ ->
        nil
    end
  end

  defp yaml_fields(yaml) do
    yaml
    |> String.split("\n")
    |> HalC2.YamlBlocks.collect()
    |> Enum.reduce_while({:ok, %{}}, fn
      {0, key, text}, {:ok, fields} -> {:cont, {:ok, Map.put(fields, key, text)}}
      {_nested, _key, _text}, read -> {:cont, read}
      line, {:ok, fields} -> yaml_field(String.trim(line), fields)
    end)
  end

  defp yaml_field("", fields), do: {:cont, {:ok, fields}}

  defp yaml_field(line, fields) do
    case String.split(line, ":", parts: 2) do
      [key, value] ->
        key = String.trim(key)

        case yaml_value(String.trim(value)) do
          {:ok, parsed} ->
            {:cont, {:ok, Map.put(fields, key, parsed)}}

          :error ->
            if key in ["name", "description"], do: {:halt, :error}, else: {:cont, {:ok, fields}}
        end

      _ ->
        {:halt, :error}
    end
  end

  # A quoted scalar keeps its inner spaces; a plain one that YAML would read
  # as something other than a string is not a string.
  defp yaml_value(<<quote, _::binary>> = value) when quote in [?", ?'] do
    if byte_size(value) >= 2 and String.ends_with?(value, <<quote>>),
      do: {:ok, String.slice(value, 1..-2//1)},
      else: :error
  end

  defp yaml_value(value) do
    cond do
      value == "" -> {:ok, nil}
      String.starts_with?(value, ["[", "{"]) -> :error
      Regex.match?(~r/^-?\d+(\.\d+)?$/, value) -> :error
      value in ~w(true false null ~) -> :error
      true -> {:ok, value}
    end
  end

  # --- attachments ----------------------------------------------------------------

  @mib 1024 * 1024
  @images ~w(image/bmp image/jpeg image/png image/webp)
  @audio ~w(audio/aac audio/flac audio/mp3 audio/mpeg audio/mp4 audio/m4a audio/x-m4a
    audio/ogg audio/wav audio/x-wav audio/webm)
  @text_mimes ~w(application/json application/javascript application/typescript
    application/xml application/yaml application/x-yaml application/x-sh)
  @text_exts ~w(.txt .md .markdown .json .jsonl .yaml .yml .toml .xml .csv .tsv .log .ini
    .cfg .conf .env .js .jsx .mjs .cjs .ts .tsx .py .rb .go .rs .java .kt .swift .c .h
    .cc .cpp .hpp .cs .php .sh .bash .zsh .fish .sql .html .htm .css .scss .less .vue
    .svelte .ex .exs .erl .lua .r .pl .dart .scala .graphql .proto)

  @doc """
  Checks a turn's attachments against what Antigravity takes, reading each
  as it will be sent: `:ok` or `{:error, message}` naming what is wrong.
  The check remembers each file's size for this turn's prompt, so one that
  grows past its limit between the check and the sending is reported as
  changed while being read.
  """
  def check_attachments(attachments) do
    Process.put(:antigravity_attachment_sizes, %{})

    case blocks(attachments, true) do
      {:ok, _blocks} -> :ok
      {:error, _} = error -> error
    end
  end

  @doc """
  The prompt blocks carrying a turn's attachments, in a form Antigravity
  takes: an image or audio clip itself, a PDF as a link without its bytes,
  a text file's text, and an MP4 as a link where `video?` says the session
  takes one (`takes_video?/3`). Text files up to 1 MiB, images up to 10 MiB,
  audio and video up to 20 MiB, and 50 MiB in all. A long pasted text, a file
  past those limits and one of another kind have no block: the message names
  where each is saved, and the agent reads it there. Only an image past them is
  refused. Ported from upstream's `buildAntigravityPrompt`.
  """
  def attachment_blocks(attachments, video? \\ false),
    do: blocks(attachments, false, video?)

  @doc """
  Whether a session takes a linked video: its release is one that reads the link (1.4.5
  on) and its `model` a Gemini one, by its id or by its name among `models`.
  """
  @spec takes_video?(String.t() | nil, String.t() | nil, [map] | nil) :: boolean
  def takes_video?(version, model, models) do
    named = Enum.find_value(models || [], &(&1["slug"] == model && &1["name"]))

    ReleaseInfo.at_least?(version, [1, 4, 5]) and
      (String.match?(model || "", ~r/\Agemini-/i) or String.match?(named || "", ~r/\Agemini\b/i))
  end

  defp blocks(attachments, record?, video? \\ false) do
    Enum.reduce_while(attachments, {:ok, [], 0}, fn attachment, {:ok, blocks, total} ->
      case attachment_block(attachment, total, record?, video?) do
        {:ok, nil, total} -> {:cont, {:ok, blocks, total}}
        {:ok, block, total} -> {:cont, {:ok, blocks ++ [block], total}}
        {:error, _} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, blocks, _total} -> {:ok, blocks}
      {:error, _} = error -> error
    end
  end

  defp attachment_block(attachment, total, record?, video?) do
    name = attachment.name
    kind = kind(attachment)

    with {:path, path} when is_binary(path) <- {:path, attachment_path(attachment)},
         {:ok, %File.Stat{type: type, size: size}} <- stat(path, name) do
      if record?,
        do:
          Process.put(
            :antigravity_attachment_sizes,
            Map.put(Process.get(:antigravity_attachment_sizes, %{}), path, size)
          )

      known = Process.get(:antigravity_attachment_sizes, %{})[path]

      cond do
        type != :regular ->
          {:error, "Could not read attachment '#{name}'."}

        pasted_text?(attachment) or kind == nil or (kind == :video and not video?) ->
          {:ok, nil, total}

        size > limit(kind) and is_integer(known) and known <= limit(kind) and not record? ->
          {:error, "Attachment '#{name}' changed while being read and is too large."}

        size > limit(kind) or total + size > 50 * @mib ->
          if kind == :image, do: {:error, too_large(name)}, else: {:ok, nil, total}

        kind in [:pdf, :video] ->
          {:ok,
           %{
             "type" => "resource_link",
             "uri" => file_uri(path),
             "name" => name,
             "mimeType" => mime(attachment),
             "size" => size
           }, total + size}

        true ->
          read_block(attachment, kind, path, total)
      end
    else
      {:path, nil} ->
        {:error, invalid_or_missing(attachment)}

      {:error, _} = error ->
        error
    end
  end

  # Antigravity takes the path out of the link as a URL's.
  defp file_uri(path),
    do: "file://" <> URI.encode(path, &(URI.char_unescaped?(&1) and &1 not in ~c"?#"))

  defp read_block(attachment, kind, path, total) do
    name = attachment.name
    limit = limit(kind)

    case read_at_most(path, limit + 1) do
      {:ok, bytes} ->
        total = total + byte_size(bytes)

        cond do
          byte_size(bytes) > limit or total > 50 * @mib ->
            {:error, "Attachment '#{name}' changed while being read and is too large."}

          kind == :image ->
            {:ok,
             %{"type" => "image", "mimeType" => mime(attachment), "data" => Base.encode64(bytes)},
             total}

          kind == :audio ->
            {:ok,
             %{"type" => "audio", "mimeType" => mime(attachment), "data" => Base.encode64(bytes)},
             total}

          not String.valid?(bytes) ->
            {:error, "Attachment '#{name}' is not a UTF-8 text file."}

          String.contains?(bytes, <<0>>) ->
            {:error, "Attachment '#{name}' contains binary data."}

          true ->
            {:ok,
             %{
               "type" => "resource",
               "resource" => %{
                 "uri" => file_uri(path),
                 "mimeType" => mime(attachment),
                 "text" => bytes
               }
             }, total}
        end

      _ ->
        {:error, "Could not read attachment '#{name}'."}
    end
  end

  defp read_at_most(path, max) do
    case File.open(path, [:read, :binary]) do
      {:ok, file} ->
        try do
          case IO.binread(file, max) do
            data when is_binary(data) -> {:ok, data}
            _ -> {:error, :read}
          end
        after
          File.close(file)
        end

      error ->
        error
    end
  end

  defp stat(path, name) do
    case File.stat(path) do
      {:ok, _} = ok -> ok
      _ -> {:error, "Could not read attachment '#{name}'."}
    end
  end

  # An attachment whose stored id cannot name a file is invalid; one whose
  # upload is simply gone could not be read.
  defp invalid_or_missing(attachment) do
    if HalC2.Attachments.valid_id?(Map.get(attachment, :id)),
      do: "Could not read attachment '#{attachment.name}'.",
      else: "Invalid attachment '#{attachment.name}'."
  end

  defp attachment_path(attachment) do
    cond do
      is_binary(Map.get(attachment, :path)) ->
        attachment.path

      HalC2.Attachments.valid_id?(Map.get(attachment, :id)) ->
        HalC2.Attachments.path(%{"id" => attachment.id})

      true ->
        nil
    end
  end

  defp pasted_text?(attachment),
    do:
      attachment.type == "file" and
        get_in(attachment, [Access.key(:source), "_tag"]) == "pasted-text"

  defp mime(attachment) do
    (attachment.mime_type || "text/plain")
    |> String.downcase()
    |> String.split(";", parts: 2)
    |> hd()
  end

  defp too_large(name),
    do:
      "Image '#{name}' is too large. Antigravity accepts images up to 10 MiB and 50 MiB of native attachments per message."

  defp limit(:image), do: 10 * @mib
  defp limit(:audio), do: 20 * @mib
  # Antigravity puts a linked video's bytes into one request to the model.
  defp limit(:video), do: 20 * @mib
  defp limit(:pdf), do: 50 * @mib
  defp limit(:text), do: @mib

  defp kind(%{type: type, mime_type: raw_mime, name: name}) do
    mime = (raw_mime || "") |> String.downcase() |> String.split(";", parts: 2) |> hd()

    cond do
      type == "image" and mime in @images -> :image
      type == "file" and mime in @audio -> :audio
      type == "file" and mime == "application/pdf" -> :pdf
      type == "file" and mime == "video/mp4" -> :video
      type == "file" and (String.starts_with?(mime, "text/") or mime in @text_mimes) -> :text
      type == "file" and String.downcase(Path.extname(name || "")) in @text_exts -> :text
      # Attachments built before they carried a type are still classified.
      type == nil and mime in @images -> :image
      type == nil and mime in @audio -> :audio
      true -> nil
    end
  end

  # --- tools ----------------------------------------------------------------------

  # The second pair is the tool's name from 1.4.5 on.
  @subagent_titles ["Running start_subagent", "Run start_subagent?"] ++
                     ["Running invoke_subagent", "Run invoke_subagent?"]

  @doc "Whether a tool call starts Antigravity subagents (not an MCP tool of that name)."
  def subagent?(call) do
    call["title"] in @subagent_titles and
      call["kind"] in [nil, "other"] and
      get_in(call, ["_meta", "is_mcp_tool_call"]) != true
  end

  defp trim(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      text -> text
    end
  end

  defp trim(_value), do: nil
end

defmodule HalC2.ProviderUpdates do
  @moduledoc """
  Whether a provider CLI is behind its latest release (`versionAdvisory` on its
  `ServerProvider` entry), and updating it (`server.updateProvider`).

  The latest version is what the install could get, as its own source says:

  - Homebrew's, what `brew info` names for its formula or cask;
  - mise's and pnpm's, what they say they would install;
  - a Claude or Codex from its own installer, the newest its release channel offers;
  - anything else, what npm on the MC's PATH says, which follows the machine's registry
    setup (the public registry's without npm); for a global npm install it is the release
    `npm outdated` says npm would install, so a `min-release-age` is honoured.

  A source that cannot say leaves it unknown, never another source's answer. Each is read
  in the background at most hourly, and only for a provider that is on, installed and says
  its version, unless the user turned off `enableProviderUpdateChecks`; providers are
  re-announced when it arrives. An update reads it again, and a refresh by hand asks the
  package manager again.

  The update runs whatever installed the CLI, told apart by where its executable really
  lives: mise (only for a tool mise holds at `latest`), the Homebrew that holds it, a
  global npm prefix, another global package manager, or the CLI's own updater. Anything
  else is reported without an update command.

  Updates through one installer run one at a time; a provider waiting its turn,
  running or finished shows it in its `updateState`. An update checks that the
  installer is still the one the providers were last reported with, and afterwards
  that the provider is no longer behind.

  An update runs in a process of its own, apart from the request that asked for it: a
  client that goes away leaves it to finish. It always ends in a `failed`, `unchanged` or
  `succeeded` state. The installer's input is closed, so one that asks a question fails
  at once instead of waiting for an answer; it is killed after 30 minutes; and an update
  whose process dies ends as failed, by a second process that watches it. A provider process that is about to start waits for
  a running update of its driver (`await/1`).

  How an update went is in memory, but that one is under way is also on disk
  (`HalC2.ProviderUpdates.UnderWay`): an MC that stopped before it ended shows it as failed
  when it starts again, and does not run it again. An installer it had started goes on by
  itself; once that brought the provider up to date, a refresh drops the failure.
  """

  require Logger

  alias HalC2.ProviderUpdates.Progress
  alias HalC2.ProviderUpdates.UnderWay

  @packages %{
    "codex" => "@openai/codex",
    "claudeAgent" => "@anthropic-ai/claude-code",
    "opencode" => "opencode-ai",
    "grok" => "@xai-official/grok",
    "pi" => "@earendil-works/pi-coding-agent"
  }
  @names %{
    "codex" => "Codex",
    "claudeAgent" => "Claude",
    "opencode" => "OpenCode",
    "grok" => "Grok",
    "pi" => "Pi"
  }
  @ttl :timer.hours(1)
  # An update is given 30 "minutes" (`:provider_update_minute` shortens one in tests)
  # before it is killed: a silent 300 MB download outlives five.
  @update_minutes 30
  @cut_off "Update stopped before it finished."
  # What the user is shown is what `run/3` runs. A mise upgrade goes under the name mise
  # configures the tool by once it has been asked, else under the provider's short name
  # (always as `mise`). A pnpm install names the release it was checked against, which
  # pnpm's own `latest` may not be, and lets the package finish installing. This asks for
  # neither: who shows or runs the command does.
  defp shown_command(_driver, path, _instance, ["mise", "upgrade", short], _latest),
    do: ["mise", "upgrade", known_mise(path)[:name] || short]

  defp shown_command(driver, _path, instance, ["pnpm", "add", "-g", package], latest) do
    name = @packages[driver]
    release = if release?(latest), do: name <> "@" <> latest, else: package
    allowed = if pnpm_allows?(driver, instance), do: ["--allow-build=" <> name], else: []
    ["pnpm", "add", "-g"] ++ allowed ++ [release]
  end

  defp shown_command(_driver, _path, _instance, command, _latest), do: command

  # What the user is told is running while it runs: the installer's own name and its
  # arguments, without the folders the path to it names.
  defp running_line([program | args]),
    do: [Path.basename(program) | args] |> Enum.join(" ") |> String.slice(0, 200)

  # What mise calls each provider's tool when it is not configured by a backend name.
  @mise_tools %{
    "codex" => "codex",
    "claudeAgent" => "claude",
    "opencode" => "opencode",
    "grok" => "grok",
    "pi" => "pi"
  }
  # Version managers: their shims resolve into the manager's own Homebrew keg.
  @version_managers ~w(mise rtx asdf volta fnm nvm n proto)

  @doc """
  The `versionAdvisory` for instance `instance` of `driver`, whose executable is at
  `path`. Each instance has its own executable, so what it was offered and how its
  update went are kept by instance.
  """
  def advisory(driver, path, current, instance \\ nil) do
    instance = instance || driver

    checks? = HalC2.Settings.settings()["enableProviderUpdateChecks"] != false
    if checks? and on?(driver, instance), do: ask_mise(driver, path, instance)
    update = update_command(driver, path, instance)

    if checks? and match?(["pnpm" | _], update) and on?(driver, instance),
      do: known(pnpm_version(driver, instance))

    # One that is off, or cannot say what it is, is behind nothing: no release is looked up.
    latest =
      if checks? and current not in [nil, "unknown"] and on?(driver, instance),
        do: latest_for(driver, path, update, instance)

    # A command the user runs by hand (WinGet) is shown, but never run for them.
    shown =
      (update && shown_command(driver, path, instance, update, latest)) ||
        manual_command(driver, path) || macports_command(path)

    # What the user was shown; an update checks the installation still matches it.
    if :persistent_term.get({__MODULE__, instance, :offered}, nil) != update,
      do: HalC2.PersistentTerm.put({__MODULE__, instance, :offered}, update)

    %{
      "status" =>
        cond do
          latest == nil or current in [nil, "unknown"] -> "unknown"
          newer?(latest, current) -> "behind_latest"
          true -> "current"
        end,
      "currentVersion" => if(current in [nil, "unknown"], do: nil, else: current),
      "latestVersion" => latest,
      "updateCommand" => shown && shell_line(shown),
      "canUpdate" => update != nil,
      "canInstallVersion" => targeted(update, "0.0.0") != nil,
      "checkedAt" => checked_at(driver),
      "message" => nil
    }
  end

  # The argv as one line a shell runs as the same argv: an argument with a space, quote
  # or other shell-special character is single-quoted.
  defp shell_line(argv), do: Enum.map_join(argv, " ", &shell_word/1)

  defp shell_word(word) do
    if Regex.match?(~r/\A[A-Za-z0-9_@%+=:,.\/-]+\z/, word),
      do: word,
      else: "'" <> String.replace(word, "'", "'\\''") <> "'"
  end

  # Whether an instance is on, for this MC or for some project on it.
  defp on?(driver, instance) do
    HalC2.Settings.instance_enabled?(instance, driver) or
      HalC2.Settings.provider_on_in_a_project?(instance)
  end

  # The newest release the install could get, as last read (`known/1`), or read now
  # rather than from the hour's cache (`read/1`): nil when its source does not answer.
  defp latest_for(driver, path, update, instance),
    do: known(source(driver, path, update, instance))

  defp reread_latest(driver, path, update, instance),
    do: read(source(driver, path, update, instance))

  # Where an install's newest release is read. Claude's own installer promotes releases on
  # its own channel (`latest` or `stable`) behind npm's, and so does Codex's; the MC's
  # managed Codex follows the release the MC pins; Homebrew and Chocolatey publish later
  # than npm; and pnpm may hold a new release back. Everything else follows the npm
  # registry (for Grok, `@xai-official/grok`, what `grok update` installs).
  defp source(driver, nil, update, _instance), do: {:npm, driver, update}

  defp source(driver, path, ["mise", "upgrade", _] = update, _instance),
    do: {:mise, path, {:npm, driver, update}}

  defp source("claudeAgent", _path, [_executable, "update"], instance),
    do: {:channel, {:claude_channel, claude_channel(instance)}}

  defp source(driver, _path, ["pnpm" | _], instance), do: pnpm_release(driver, instance)

  defp source(driver, path, update, instance) do
    cond do
      driver == "claudeAgent" and update == nil and chocolatey?(path) ->
        :choco

      driver == "codex" and HalC2.Codex.Installation.managed?(path) ->
        {:pinned, HalC2.Codex.Installation.release()[:version]}

      driver == "codex" and standalone_codex?(path) ->
        {:channel, {:codex_channel, "latest"}}

      update == nil or match?([_, "upgrade" | _], update) ->
        case homebrew(driver, path, instance) do
          nil -> {:npm, driver, update}
          keg -> homebrew_release(keg, driver, instance)
        end

      true ->
        {:npm, driver, update}
    end
  end

  defp known({:npm, driver, update}), do: latest(driver, update)
  defp known({:channel, channel}), do: channel_latest(channel)
  defp known(:choco), do: choco_latest()
  defp known({:pinned, version}), do: version
  defp known({:asked, key, ask}), do: remembered(key, ask)

  # What mise offers, once it has been asked; until then what the driver's registry does.
  defp known({:mise, path, registry}) do
    case known_mise(path) do
      %{latest: latest} -> latest
      _ -> known(registry)
    end
  end

  # What is known without asking for it.
  defp heard({:pinned, version}), do: version

  defp heard({:asked, key, _ask}),
    do: elem(:persistent_term.get({__MODULE__, key}, {nil, nil}), 0)

  defp read({:npm, driver, update}), do: read_latest(driver, update)
  defp read({:channel, channel}), do: read_channel(channel)
  defp read(:choco), do: read_choco()
  defp read({:asked, key, ask}), do: remember(key, ask)
  # mise is read as a whole, before this (`read_mise/3`).
  defp read(source), do: known(source)

  # What `ask` last answered, kept by `key`; one that is missing or older than an hour is
  # asked for in the background, and nil until it has answered.
  defp remembered(key, ask) do
    case :persistent_term.get({__MODULE__, key}, nil) do
      {answer, read_at} ->
        if System.monotonic_time(:millisecond) - read_at > @ttl, do: refresh_answer(key, ask)
        answer

      nil ->
        refresh_answer(key, ask)
        nil
    end
  end

  defp refresh_answer(key, ask) do
    reading = {__MODULE__, key, :reading}

    if Application.get_env(:hal_c2, :provider_update_checks, true) &&
         :persistent_term.get(reading, false) == false do
      HalC2.PersistentTerm.put(reading, true)

      Task.start(fn ->
        try do
          remember(key, ask)
        after
          HalC2.PersistentTerm.put(reading, false)
          # Found or not, the read ended, and open clients hear so.
          HalC2.Settings.notify_providers()
        end
      end)
    end
  end

  # Asks now and keeps the answer; one that could not be had keeps what an earlier read
  # found, and when this one tried.
  defp remember(key, ask) do
    now = System.monotonic_time(:millisecond)

    case ask.() do
      {:ok, answer} ->
        HalC2.PersistentTerm.put({__MODULE__, key}, {answer, now})
        answer

      :error ->
        [_source | asked] = Tuple.to_list(key)
        Logger.warning("Provider version lookup failed: #{Enum.join(asked, " ")}")
        {last, _} = :persistent_term.get({__MODULE__, key}, {nil, now})
        HalC2.PersistentTerm.put({__MODULE__, key}, {last, now})
        nil
    end
  end

  @doc """
  Reads the newest release of every provider that is on and has said its version again
  now, whatever is remembered: a new model often comes with the release that runs it, and
  the two are to be offered together. A source that does not answer leaves what was known.
  """
  @spec reread_latest() :: :ok
  def reread_latest do
    reread(:all, &reread_latest/4)
  end

  @doc """
  Asks the package managers that installed `ids` again, for a refresh by hand: their user
  may just have updated Homebrew. A registry or a release channel is still read at most
  hourly.
  """
  @spec reread_installers(:all | [String.t()]) :: :ok
  def reread_installers(ids) do
    reread(ids, fn driver, path, update, instance ->
      case source(driver, path, update, instance) do
        {:asked, key, ask} -> remember(key, ask)
        :choco -> read_choco()
        _ -> :ok
      end
    end)
  end

  # Runs `read` for each install of the instances `ids` that is on and has said its
  # version, mise asked first about one it owns.
  defp reread(ids, read) do
    if HalC2.Settings.settings()["enableProviderUpdateChecks"] != false and
         Application.get_env(:hal_c2, :provider_update_checks, true) do
      installs =
        for driver <- Map.keys(@packages),
            instance <- [driver | HalC2.Settings.instances_of(driver)],
            ids == :all or instance in ids,
            on?(driver, instance),
            path = executable(driver, instance),
            version_known?(driver, instance, path),
            do: {driver, path, instance}

      installs
      # Instances of one executable share its release, but for Claude's channel and what
      # pnpm is told, which each instance's own settings choose.
      |> Enum.uniq_by(fn {driver, path, instance} ->
        {driver, path, driver == "claudeAgent" && claude_channel(instance),
         match?(["pnpm" | _], update_command(driver, path, instance)) &&
           env_id(update_env(driver, instance, ["pnpm"]))}
      end)
      |> Task.async_stream(
        fn {driver, path, instance} ->
          read_mise(driver, path, instance)
          read.(driver, path, update_command(driver, path, instance), instance)
        end,
        timeout: 30_000,
        on_timeout: :kill_task
      )
      |> Stream.run()
    end

    :ok
  end

  # Codex's own installer (its `install.sh`) keeps its releases in the Codex home, under
  # `packages/standalone`, and links `codex` to the current one.
  defp standalone_codex?(path), do: String.contains?(real_path(path), "/packages/standalone/")

  # The channel a native Claude install follows, from the `autoUpdatesChannel`
  # of the instance's Claude settings; `latest` when it does not say. Only that
  # fixed file under the instance's config directory is read.
  # sobelow_skip ["Traversal.FileModule"]
  defp claude_channel(instance) do
    path =
      Path.join(HalC2.Claude.Provider.config_dir(instance || "claudeAgent"), "settings.json")

    with {:ok, text} <- File.read(path),
         {:ok, %{"autoUpdatesChannel" => channel}} when channel in ["latest", "stable"] <-
           HalC2.Claude.Skills.decode_lenient(text) do
      channel
    else
      _ -> "latest"
    end
  end

  # The newest version a channel (`{:claude_channel | :codex_channel, name}`) offers, as
  # last read; one that does not answer (or answers with something unreadable) leaves it
  # unknown rather than falling back to npm's releases.
  defp channel_latest({provider, name} = channel) do
    case :persistent_term.get({__MODULE__, provider, name}, nil) do
      {version, read_at} ->
        if System.monotonic_time(:millisecond) - read_at > @ttl, do: refresh_channel(channel)
        version

      nil ->
        refresh_channel(channel)
        nil
    end
  end

  defp refresh_channel({provider, name} = channel) do
    key = {__MODULE__, provider, name, :reading}

    if Application.get_env(:hal_c2, :provider_update_checks, true) &&
         :persistent_term.get(key, false) == false do
      HalC2.PersistentTerm.put(key, true)

      Task.start(fn ->
        try do
          if read_channel(channel), do: HalC2.Settings.notify_providers()
        after
          HalC2.PersistentTerm.put(key, false)
        end
      end)
    end
  end

  # Reads the channel now and keeps what it found; answers it, or nil when the read found
  # nothing (which keeps what an earlier read found, and when this one tried).
  defp read_channel({provider, name} = channel) do
    key = {__MODULE__, provider, name}
    now = System.monotonic_time(:millisecond)
    version = channel_version(channel)
    {last, _} = :persistent_term.get(key, {nil, now})
    HalC2.PersistentTerm.put(key, {version || last, now})
    version
  end

  # Claude's channel file is the version it currently offers, as plain text; Codex's is
  # the release it offers, as GitHub describes one (`:codex_channels_url` stands in for
  # its host in tests).
  defp channel_version({:claude_channel, name}) do
    with body when is_binary(body) <-
           get_channel(~c"https://downloads.claude.ai/claude-code-releases/#{name}"),
         do: parse_channel_version(body)
  end

  defp channel_version({:codex_channel, name}) do
    base =
      Application.get_env(
        :hal_c2,
        :codex_channels_url,
        "https://releases.openai.com/codex/channels"
      )

    with body when is_binary(body) <- get_channel(~c"#{base}/#{name}"),
         {:ok, %{"tag_name" => "rust-v" <> version}} <- JSON.decode(body),
         true <- version =~ ~r/\A\d+\.\d+\.\d+\z/ do
      version
    else
      _ -> nil
    end
  end

  defp get_channel(url) do
    case :httpc.request(:get, {url, []}, [timeout: 4_000] ++ ssl(url), body_format: :binary) do
      {:ok, {{_, 200, _}, _, body}} -> body
      _ -> nil
    end
  rescue
    _ -> nil
  end

  @doc false
  def parse_channel_version(body) when is_binary(body) do
    version = body |> String.trim() |> String.trim_leading("v")

    case Version.parse(version) do
      {:ok, _} -> version
      :error -> nil
    end
  end

  # A command the MC shows but does not run: WinGet owns its Claude installs,
  # and updating one through `claude update` would fight it.
  # Chocolatey owns its installs the same way, and a second native copy beside it
  # (upstream #22941) would leave the Chocolatey one behind.
  defp manual_command("claudeAgent", path) do
    normalized = path |> String.replace("\\", "/") |> String.downcase()

    cond do
      String.contains?(normalized, "/winget/") -> ["winget", "upgrade", "Anthropic.ClaudeCode"]
      chocolatey?(path) -> ["choco", "upgrade", "claude-code"]
      true -> nil
    end
  end

  defp manual_command(_driver, _path), do: nil

  # MacPorts upgrades what it installed, as root: the user runs that.
  defp macports_command(nil), do: nil

  defp macports_command(path) do
    with name when is_binary(name) <- macport(path),
         do: ["sudo", "port", "upgrade", name],
         else: (_ -> nil)
  end

  # Whether no updater here can replace the CLI: the Nix store is read-only, and a
  # MacPorts prefix is root's (until MacPorts said whose the file is, it counts as its).
  defp by_hand?(path),
    do:
      nix_store?(path) or nix_store?(HalC2.Paths.canonical(path) || path) or macport(path) != nil

  defp nix_store?(path),
    do: String.starts_with?(path, Application.get_env(:hal_c2, :nix_store, "/nix/store/"))

  # The MacPorts port that installed the CLI, as `port` last said: its name, `:unknown`
  # when MacPorts has not said or could not, or nil when none did (npm's global packages
  # live under the same prefix). Asked in the background, at most hourly.
  defp macport(path) do
    beside = Path.join(Path.dirname(path), "port")
    port = if File.regular?(beside), do: beside, else: System.find_executable("port")
    prefix = port && HalC2.Paths.canonical(port |> Path.dirname() |> Path.dirname())
    real = HalC2.Paths.canonical(path)

    if prefix && real && String.starts_with?(real, prefix <> "/") do
      {owner, read_at} = :persistent_term.get({__MODULE__, :macport, real}, {:unknown, nil})

      if read_at == nil or System.monotonic_time(:millisecond) - read_at > @ttl,
        do: refresh_macport(port, real, owner)

      owner
    end
  end

  defp refresh_macport(port, real, before) do
    key = {__MODULE__, :macport, real}

    if :persistent_term.get({key, :reading}, false) == false do
      HalC2.PersistentTerm.put({key, :reading}, true)

      Task.start(fn ->
        try do
          owner = read_macport(port, real)
          HalC2.PersistentTerm.put(key, {owner, System.monotonic_time(:millisecond)})
          if owner != before, do: HalC2.Settings.notify_providers()
        after
          HalC2.PersistentTerm.put({key, :reading}, false)
        end
      end)
    end
  end

  defp read_macport(port, real) do
    case HalC2.Command.run(port, ["provides", real], timeout: 30_000) do
      {:ok, %{stdout: out}} ->
        case Regex.run(~r/ is provided by: ([\w.+-]+)\s*$/m, out) do
          [_, name] -> name
          nil -> if String.contains?(out, " is not provided by "), do: nil, else: :unknown
        end

      {:error, _} ->
        :unknown
    end
  end

  defp chocolatey?(path),
    do: path |> String.replace("\\", "/") |> String.downcase() |> String.contains?("/chocolatey/")

  # The version Chocolatey offers `claude-code`, as last read, starting a read when it is
  # missing or stale. Like the release channel's, an unanswered lookup leaves it unknown.
  defp choco_latest do
    case :persistent_term.get({__MODULE__, :choco, "claude-code"}, nil) do
      {version, read_at} ->
        if System.monotonic_time(:millisecond) - read_at > @ttl, do: refresh_choco()
        version

      nil ->
        refresh_choco()
        nil
    end
  end

  defp refresh_choco do
    key = {__MODULE__, :choco, "claude-code", :reading}

    if Application.get_env(:hal_c2, :provider_update_checks, true) &&
         :persistent_term.get(key, false) == false do
      HalC2.PersistentTerm.put(key, true)

      Task.start(fn ->
        try do
          read_choco()
        after
          HalC2.PersistentTerm.put(key, false)
          # Found or not, the read ended, and open clients hear so.
          HalC2.Settings.notify_providers()
        end
      end)
    end
  end

  # Asks the `choco` on the PATH (list args, no shell) within ten seconds and keeps what
  # it said; answers it, or nil.
  # sobelow_skip ["CI.System"]
  defp read_choco do
    with choco when is_binary(choco) <- System.find_executable("choco"),
         task =
           Task.async(fn ->
             System.cmd(choco, ["search", "claude-code", "--exact", "--limit-output"],
               stderr_to_stdout: true
             )
           end),
         {:ok, {out, 0}} <- Task.yield(task, 10_000) || Task.shutdown(task, :brutal_kill),
         [_, version] <- Regex.run(~r/^claude-code\|(\d+(?:\.\d+){1,3})\s*$/m, out) do
      HalC2.PersistentTerm.put(
        {__MODULE__, :choco, "claude-code"},
        {version, System.monotonic_time(:millisecond)}
      )

      version
    else
      _ -> nil
    end
  rescue
    _ -> nil
  end

  @doc """
  `server.updateProvider`: runs the provider's updater, then reports providers again.
  A `targetVersion` installs that exact release instead of the latest, which only
  npm installs can do (`canInstallVersion`). An `instanceId` updates that instance's
  executable instead of the driver's built-in one.
  """
  def update(%{"provider" => driver} = input) do
    # The answer comes with the observer's end, however it ends, under a tag of its own.
    tag = make_ref()
    :erlang.spawn_opt(HalC2.Pump, :run, [__MODULE__, {:observe, input}], monitor: [tag: tag])
    HalC2.Pump.run(__MODULE__, {:update, tag, driver})
  end

  # The waits, run by `HalC2.Pump`: a request's for its update's observer (`update/1`), the
  # observer's for the update, and `await/1`'s for one another caller runs.
  @doc false
  def step({:update, tag, _driver} = state, :start),
    do: {:receive, %{tag => true}, :infinity, state}

  def step({:update, _, driver}, {:message, {_, _, :process, _, reason}}) do
    case reason do
      {:shutdown, {:updated, result}} -> {:done, result}
      _ -> {:done, error(driver, @cut_off)}
    end
  end

  # The observer holds the instance from before the update starts until its end is
  # recorded, so no other update can start between the two.
  def step({:observe, %{"provider" => driver} = input}, :start) do
    instance = input["instanceId"] || driver

    case accept(driver, instance, input["targetVersion"]) do
      {:ok, command} ->
        tag = make_ref()
        update = fn -> run_update(driver, instance, command, input["targetVersion"]) end

        {pid, _ref} =
          :erlang.spawn_opt(fn -> exit({:shutdown, {:updated, update.()}}) end,
            monitor: [tag: tag]
          )

        {:receive, %{tag => true}, :infinity, {:observe, pid, driver, instance}}

      refused ->
        exit({:shutdown, {:updated, refused}})
    end
  end

  def step({:observe, pid, driver, instance}, {:message, {_, _, :process, pid, reason}}) do
    result =
      case reason do
        {:shutdown, {:updated, result}} -> result
        _ -> cut_off(driver, instance, pid)
      end

    release(instance)
    exit({:shutdown, {:updated, result}})
  end

  def step({:await, tag, ms} = state, :start), do: {:receive, %{tag => true}, ms, state}
  def step({:await, _tag, _ms}, _ended_or_timeout), do: {:done, :ok}

  # The update's process died where it was. Its state is ended unless it never got one.
  defp cut_off(driver, instance, pid) do
    case :persistent_term.get({__MODULE__, instance, :state}, nil) do
      %{:owner => ^pid, "status" => status, "startedAt" => started}
      when status in ["queued", "running"] ->
        failed(driver, instance, started, @cut_off)

      _ ->
        error(driver, @cut_off)
    end
  end

  @doc """
  Ends the updates the MC before this one left unfinished as failed, before it takes
  requests: nothing in this one runs them. One this MC knows of is left alone.
  """
  @spec start_cut_off() :: :ignore
  def start_cut_off do
    for {instance, started} <- UnderWay.all(),
        :persistent_term.get({__MODULE__, instance, :state}, nil) == nil,
        do: put_state(instance, "failed", started, @cut_off)

    :ignore
  end

  @doc """
  Waits for the update each instance of `driver` is running, one after the other: they
  often share the executable an installer is replacing. One still queued behind another
  installer is not waited for. A wait ends with the update's process, which its
  30-minute limit ends if nothing else does, and in any case five minutes after that. A
  caller that has to wait emits `[:hal_c2, :provider_updates, :wait]` with the `instance`.
  """
  @spec await(String.t()) :: :ok
  def await(driver) do
    for instance <- [driver | HalC2.Settings.instances_of(driver)],
        {owner, ms} <- [under_way(instance)] do
      tag = make_ref()
      ref = Process.monitor(owner, tag: tag)
      :telemetry.execute([:hal_c2, :provider_updates, :wait], %{}, %{instance: instance})
      HalC2.Pump.run(__MODULE__, {:await, tag, ms})
      Process.demonitor(ref, [:flush])
    end

    :ok
  end

  @doc """
  Whether `await/1` would wait for an update of `driver`. A provider runtime asks before it
  starts a CLI for a turn, and answers the turn `:provider_updating` rather than wait
  itself: a runtime that waits could not be told to stop.
  """
  @spec running?(String.t()) :: boolean
  def running?(driver),
    do: Enum.any?([driver | HalC2.Settings.instances_of(driver)], &(under_way(&1) != nil))

  # The process of the update `instance` is running, and for how many more milliseconds it
  # is waited for; nil when there is none.
  defp under_way(instance) do
    with %{:owner => owner, :until => until, "status" => "running"} <-
           :persistent_term.get({__MODULE__, instance, :state}, nil),
         ms when ms > 0 <- until - System.monotonic_time(:millisecond),
         true <- Process.alive?(owner) do
      {owner, ms}
    else
      _ -> nil
    end
  end

  defp minute, do: Application.get_env(:hal_c2, :provider_update_minute, :timer.minutes(1))

  # The command that updates the instance, which the caller then holds (`release/1`), or why
  # it cannot be updated.
  defp accept(driver, instance, target) do
    with {:path, path} when is_binary(path) <- {:path, executable(driver, instance)},
         {:command, [_ | _] = command} <- {:command, update_command(driver, path, instance)},
         {:target, true} <- {:target, target == nil or targeted(command, target) != nil},
         {:idle, true} <- {:idle, claim(instance)} do
      {:ok, command}
    else
      {:idle, false} ->
        error(driver, "An update is already running for this provider.")

      {:path, _} ->
        error(driver, "#{@names[driver] || driver} is not installed on this machine.")

      {:command, _} ->
        error(driver, "This installation cannot be updated from here.")

      {:target, _} ->
        error(driver, "This installation cannot install v#{target}.")
    end
  rescue
    exception -> error(driver, Exception.message(exception))
  end

  defp run_update(driver, instance, command, target) do
    locked(lock_key(command), instance, fn -> run(driver, instance, target) end)
  rescue
    exception -> failed(driver, instance, nil, Exception.message(exception))
  end

  @doc "Adds the provider's `updateState` to its entry, once it has been updated."
  def put_state(%{"driver" => driver} = entry) do
    case :persistent_term.get({__MODULE__, entry["instanceId"] || driver, :state}, nil) do
      nil -> entry
      state -> Map.put(entry, "updateState", Map.drop(state, [:owner, :until]))
    end
  end

  @doc """
  Reads the versions of `ids` again, for a refresh by hand: a provider may have been
  updated outside HAL-C2. An ACP agent's is read as it starts again, not here, and a
  Codex that is off has none read.
  """
  @spec reread_versions([String.t()]) :: :ok
  def reread_versions(ids) do
    for driver <- ["codex", "claudeAgent"],
        instance <- [driver | HalC2.Settings.instances_of(driver)],
        instance in ids,
        driver != "codex" or on?(driver, instance),
        path = executable(driver, instance),
        do: forget_version(driver, instance, path)

    :ok
  end

  @doc """
  Drops how the last update of each of `ids` ended when it did not succeed and the
  provider is at its latest version now: it was updated since, outside HAL-C2, and the
  error would only mislead. An unknown version or latest keeps it, and an update that
  started since is another one, which keeps its state.
  """
  @spec retire_ended([String.t()]) :: :ok
  def retire_ended(ids) do
    ended =
      for id <- ids,
          %{"status" => status} = state when status in ["failed", "unchanged"] <- [
            :persistent_term.get({__MODULE__, id, :state}, nil)
          ],
          into: %{},
          do: {id, state}

    for %{"instanceId" => id, "versionAdvisory" => %{"status" => "current"}} <-
          if(ended == %{}, do: [], else: HalC2.Environment.providers()),
        is_map_key(ended, id),
        do: erase_state(id, ended[id])

    :ok
  end

  # Erases exactly `state`: an update may have written a newer one since it was read.
  defp erase_state(instance, state) do
    key = {__MODULE__, instance, :state}

    writing(instance, fn ->
      if :persistent_term.get(key, nil) == state, do: :persistent_term.erase(key)
    end)
  end

  # Every write of an instance's state holds this, so `erase_state/2` compares and erases
  # with none in between. Nothing under it waits for anything.
  defp writing(instance, fun),
    do: :global.trans({{__MODULE__, :state, instance}, self()}, fun, [node()])

  # One update per instance at a time, held by its observer from the request to its end,
  # queued or running; a second is refused, not queued behind it.
  defp claim(instance),
    do: :global.set_lock({{__MODULE__, :instance, instance}, self()}, [node()], 0)

  defp release(instance),
    do: :global.del_lock({{__MODULE__, :instance, instance}, self()}, [node()])

  # One installer runs one update at a time; the others wait their turn, queued.
  defp locked(key, instance, fun) do
    lock = {{__MODULE__, key}, self()}

    unless :global.set_lock(lock, [node()], 0) do
      put_state(instance, "queued", nil, "Waiting for another provider update to finish.")
      true = :global.set_lock(lock, [node()])
    end

    try do
      fun.()
    after
      :global.del_lock(lock, [node()])
    end
  end

  defp lock_key([program | _] = command) do
    cond do
      program == "brew" or String.ends_with?(program, "/bin/brew") ->
        "homebrew"

      match?([_, "install", "-g", "--prefix", _ | _], command) ->
        "npm-global:" <> Enum.at(command, 4)

      true ->
        "self:" <> program
    end
  end

  # The program comes only from `update_command/2`: the provider's own binary, the
  # npm beside it, the proven `<prefix>/bin/brew`, or the package manager that owns
  # the install (vp, bun, pnpm), from its own root or, as a bare name, found by
  # `resolve/2` on the provider's PATH; list args, no shell.
  # sobelow_skip ["CI.System"]
  defp run(driver, instance, target) do
    started = HalC2.Orchestration.Entities.now()
    put_state(instance, "running", started, "Checking for the latest version")
    offered = :persistent_term.get({__MODULE__, instance, :offered}, nil)
    path = executable(driver, instance)

    if HalC2.Settings.settings()["enableProviderUpdateChecks"] != false and
         Application.get_env(:hal_c2, :provider_update_checks, true),
       do: read_mise(driver, path, instance)

    command = path && update_command(driver, path, instance)
    # Read once: the release checked below is the one the installer would fetch.
    latest = command && target == nil && fresh_latest(driver, path, command, instance)

    cond do
      command == nil or (offered != nil and offered != command) ->
        failed(driver, instance, started, "Provider installation changed. Refresh and try again.")

      refusal = refusal(driver, instance, path, command, target, latest) ->
        failed(driver, instance, started, refusal)

      # Upstream #24763: a provider a fresh probe finds current needs no installer.
      target == nil and current?(driver, instance, path, latest) ->
        put_state(instance, "succeeded", started, done(instance, "Already up to date."))
        {:ok, %{"providers" => HalC2.Environment.providers()}}

      true ->
        argv = if target, do: targeted(command, target), else: command
        env = update_env(driver, instance, command)
        # Asked of the pnpm on this machine, so with version checks off too.
        if match?(["pnpm" | _], command), do: read(pnpm_version(driver, instance))
        release = latest || latest_for(driver, path, command, instance)
        shown = shown_command(driver, path, instance, argv, release)
        progress(instance, self(), "Running " <> running_line(shown))

        case command(shown, env, {instance, self()}) do
          {0, output, _line} ->
            progress(instance, self(), "Verifying the installed version")
            verify(driver, instance, started, output, target)

          {:timeout, output} ->
            failed(
              driver,
              instance,
              started,
              "Update timed out after #{@update_minutes} minutes.",
              output
            )

          {status, output, line} when is_integer(status) ->
            failed(
              driver,
              instance,
              started,
              "Update command exited with code #{status}#{line}",
              output
            )

          {:error, reason} ->
            failed(driver, instance, started, "Failed to run update command: #{reason}")
        end
    end
  end

  # Why the release an update would install may not be installed here, or nil. A
  # chosen version must still be the one the provider's compatibility policy
  # recommends, and supported; the latest must not be broken or unsupported. The
  # policy may have changed since the user was offered the update.
  defp refusal(driver, instance, path, command, target, latest) do
    candidate = target || latest || latest_for(driver, path, command, instance)
    advisory = candidate && HalC2.ProviderCompatibility.for_version(driver, candidate)

    cond do
      target != nil and
          (advisory == nil or advisory["recommendedVersion"] != target or
             advisory["status"] != "supported") ->
        "This version is no longer recommended or this installer cannot install a specific version. Refresh provider settings."

      target == nil and advisory != nil and advisory["status"] in ["broken", "unsupported"] ->
        "The latest provider version is incompatible with this HAL-C2 release. Review provider settings."

      true ->
        nil
    end
  end

  # The latest release read now rather than from the hour's cache. With version
  # checks off, only what is already known.
  defp fresh_latest(driver, path, command, instance) do
    if Application.get_env(:hal_c2, :provider_update_checks, true),
      do: reread_latest(driver, path, command, instance),
      else: latest_for(driver, path, command, instance)
  end

  # Whether the instance is installed at the latest release, both read afresh: the
  # version it runs, and the latest from its source (a latest that cannot be read is
  # not proof the provider is current). With version checks off, the latest is only
  # what is already known.
  defp current?(driver, instance, path, latest) do
    forget_version(driver, instance, path)

    with true <- is_binary(latest),
         %{} = entry <- Enum.find(HalC2.Environment.providers(), &(&1["instanceId"] == instance)) do
      entry["installed"] != false and entry["versionAdvisory"]["status"] == "current" and
        entry["versionAdvisory"]["latestVersion"] == latest
    else
      _ -> false
    end
  end

  # What a failed updater said last, for the message the user is told: the last line of
  # stderr (else stdout) that mentions an error or failure, else the last line of stderr
  # (else stdout) at all, at most 200 characters. An updater prints its error first and
  # a hint to run its diagnostics last. ": <line>", or "." when it printed nothing.
  @doc false
  def failure_line(out, err) do
    [err, out] = for text <- [err, out], do: lines(text)
    pick = fn lines -> Enum.find(Enum.reverse(lines), &(&1 =~ ~r/error|fail/i)) end
    line = pick.(err) || pick.(out) || List.last(err) || List.last(out)
    if line, do: ": " <> String.slice(line, 0, 200), else: "."
  end

  defp lines(text) do
    text
    |> String.replace_invalid()
    |> String.split("\n")
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
  end

  # Runs an update's argv, for at most `:provider_update_minute` a minute, 30 of them,
  # and answers its exit status (or `:timeout`) and what it printed: stderr then
  # stdout, each read up to 10,000 bytes, and of that the first 10,000 characters.
  # Its input is empty and closed: nobody is there to answer it.
  defp command(argv, env, progress) do
    [program | args] = resolve(argv, env)

    case HalC2.Command.run(program, args,
           env: env,
           input: "",
           timeout: @update_minutes * minute(),
           max_bytes: 10_000,
           output: :truncate,
           on_output: watching(progress)
         ) do
      {:ok, %{code: code, stdout: out, stderr: err}} ->
        {code, output(out, err), failure_line(out, err)}

      {:error, {:timed_out, _message}} ->
        {:timeout, nil}

      {:error, {_reason, message}} ->
        {:error, message}
    end
  end

  # Asks mise about the executable in the background, when mise owns it and what it
  # said is missing or stale.
  defp ask_mise(driver, path, instance) do
    if mise_owned?(driver, path) do
      case :persistent_term.get({__MODULE__, :mise_tool, path}, nil) do
        {_, read_at} ->
          if System.monotonic_time(:millisecond) - read_at > @ttl,
            do: refresh_mise(driver, path, instance)

        nil ->
          refresh_mise(driver, path, instance)
      end
    end
  end

  defp known_mise(path) do
    case :persistent_term.get({__MODULE__, :mise_tool, path}, nil) do
      {tool, _read_at} when is_map(tool) -> tool
      _ -> %{}
    end
  end

  defp refresh_mise(driver, path, instance) do
    key = {__MODULE__, :mise_tool, path, :reading}

    if Application.get_env(:hal_c2, :provider_update_checks, true) &&
         :persistent_term.get(key, false) == false do
      HalC2.PersistentTerm.put(key, true)

      Task.start(fn ->
        try do
          read_mise(driver, path, instance)
        after
          HalC2.PersistentTerm.put(key, false)
          # Found or not, the read ended, and open clients hear so.
          HalC2.Settings.notify_providers()
        end
      end)
    end
  end

  # Asks mise now and keeps what it said; a mise that does not answer keeps what an
  # earlier read found.
  defp read_mise(driver, path, instance) do
    if mise_owned?(driver, path) do
      short = @mise_tools[driver]
      env = update_env(driver, instance, ["mise", "upgrade", short])
      mise = hd(resolve(["mise"], env))

      tool =
        case mise_lookup(mise, path, short, env) do
          {:ok, tool} -> tool
          :error -> known_mise(path)
        end

      now = System.monotonic_time(:millisecond)
      HalC2.PersistentTerm.put({__MODULE__, :mise_tool, path}, {tool, now})
    end
  end

  # The tool whose installs hold the executable: the `:name` mise lists it under, whether
  # it `:tracks` mise's latest version (only then does `mise upgrade` move it), and that
  # `:latest` version. `:error` when mise does not answer.
  defp mise_lookup(mise, path, short, env) do
    owner =
      if mise_shim?(path) do
        with {:ok, text} <- mise_out(mise, ["which", Path.basename(path)], env),
             do: {:ok, String.trim(text)}
      else
        {:ok, real_path(path)}
      end

    with {:ok, owner} when owner != "" <- owner,
         {:ok, text} <- mise_out(mise, ["ls", "--json", "--installed"], env),
         {:ok, %{} = tools} <- JSON.decode(String.trim(text)) do
      # Node's installs also hold what npm put in them, which is npm's.
      found =
        Enum.find_value(tools, fn {name, installs} ->
          install = name != "node" && holding(installs, owner)
          install && {name, install}
        end)

      case found do
        {name, %{"active" => true, "requested_version" => "latest"}} ->
          {:ok, %{name: name, tracks: true, latest: mise_release(mise, name, env)}}

        {name, _pinned} ->
          {:ok, %{name: name, tracks: false}}

        nil ->
          {:ok, %{name: short, tracks: false}}
      end
    else
      :error -> :error
      _ -> {:ok, %{name: short, tracks: false}}
    end
  end

  defp mise_release(mise, name, env) do
    with {:ok, text} <- mise_out(mise, ["latest", name], env),
         version = String.trim(text),
         true <- Regex.match?(~r/\A\d+(\.\d+)*(-[0-9A-Za-z.-]+)?\z/, version) do
      version
    else
      _ -> nil
    end
  end

  defp holding(installs, owner) do
    is_list(installs) &&
      Enum.find(installs, fn
        %{"install_path" => root} when is_binary(root) and root != "" ->
          String.starts_with?(owner, String.trim_trailing(root, "/") <> "/")

        _ ->
          false
      end)
  end

  # What mise printed when it exited 0, `:refused` when it exited otherwise, `:error`
  # when it did not answer within `:mise_lookup_timeout` (it is stopped by then) or
  # could not start.
  defp mise_out(mise, args, env) do
    timeout = Application.get_env(:hal_c2, :mise_lookup_timeout, 10_000)

    case HalC2.Command.run(mise, args, env: env, timeout: timeout) do
      {:ok, %{code: 0, stdout: out}} -> {:ok, out}
      {:ok, _} -> :refused
      {:error, _} -> :error
    end
  end

  # A bare program name is found on the PATH the update runs with, not the MC's own.
  defp resolve([program | args] = argv, env) do
    case not String.contains?(program, "/") && on_path(program, env) do
      found when is_binary(found) -> [found | args]
      _ -> argv
    end
  end

  # The program `name` is with `env`, whose PATH stands in for the MC's, or nil.
  defp on_path(name, env) do
    with {_, path} <- List.keyfind(env, "PATH", 0),
         found when is_list(found) <-
           :os.find_executable(String.to_charlist(name), String.to_charlist(path)) do
      to_string(found)
    else
      nil -> System.find_executable(name)
      false -> nil
    end
  end

  defp output(out, err) do
    [err, out]
    |> Enum.map(&String.replace_invalid/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.join("\n\n")
    |> String.trim()
    |> case do
      "" -> nil
      text -> String.slice(text, 0, 10_000)
    end
  end

  # "Succeeded" needs the provider to be installed and no longer behind, or at the
  # version that was asked for, and a new CLI that answers its check.
  defp verify(driver, instance, started, output, target) do
    path = executable(driver, instance)
    forget_version(driver, instance, path)
    checked? = check_updated(driver, instance, path)
    entry = Enum.find(HalC2.Environment.providers(), &(&1["instanceId"] == instance))

    {status, message} =
      cond do
        entry == nil or entry["version"] in [nil, "unknown"] ->
          {"unchanged",
           "Update command completed, but HAL-C2 could not verify the provider version."}

        target != nil and entry["version"] != target ->
          {"unchanged", "Install completed, but the provider does not report v#{target}."}

        target == nil and entry["versionAdvisory"]["status"] == "behind_latest" ->
          {"unchanged",
           "Update command completed, but HAL-C2 still detects an outdated provider version."}

        not checked? ->
          {"unchanged",
           "Update command completed, but HAL-C2 could not verify the new version: it did not list its models."}

        true ->
          {"succeeded", done(instance, "Provider updated.")}
      end

    put_state(instance, status, started, message, output)
    {:ok, %{"providers" => HalC2.Environment.providers()}}
  end

  # The user's own OpenCode server on this machine keeps the version it was started with,
  # and is theirs to restart.
  defp done(instance, message) do
    if HalC2.Acp.server_behind?(instance),
      do:
        "OpenCode CLI updated. Restart the configured local OpenCode server to use the new version.",
      else: message
  end

  # Every account on the updated CLI reads its models from the new one (upstream #14319);
  # false when the Codex of `instance` did not list them. A Claude that does not answer
  # keeps the models it listed before.
  defp check_updated("codex", instance, path) do
    accounts = accounts_on("codex", path)
    HalC2.Codex.Provider.load(accounts)
    instance not in accounts or HalC2.Codex.Provider.models_read?(instance)
  end

  defp check_updated("claudeAgent", _instance, path) do
    HalC2.Claude.Provider.load(accounts_on("claudeAgent", path))
    true
  end

  # `forget_version/3` had the agent of `instance` read again.
  defp check_updated(driver, instance, path) do
    Enum.each(accounts_on(driver, path) -- [instance], &HalC2.Acp.reload/1)
    true
  end

  defp accounts_on(driver, path) do
    for id <- [driver | HalC2.Settings.instances_of(driver)],
        on?(driver, id),
        path != nil and executable(driver, id) == path,
        do: id
  end

  defp failed(driver, instance, started, reason, output \\ nil) do
    message = if reason == "", do: "The update failed.", else: reason
    put_state(instance, "failed", started, message, output)
    error(driver, reason)
  end

  defp put_state(instance, status, started, message, output \\ nil) do
    finished =
      if status in ["succeeded", "failed", "unchanged"], do: HalC2.Orchestration.Entities.now()

    # `:owner` is the update's process, and `:until` when it is no longer waited for
    # (`await/1`): neither is sent to clients (`put_state/1`).
    until = System.monotonic_time(:millisecond) + (@update_minutes + 5) * minute()

    state = %{
      :owner => self(),
      :until => until,
      "status" => status,
      "startedAt" => started,
      "finishedAt" => finished,
      "message" => message,
      "output" => output
    }

    key = {__MODULE__, instance, :state}

    writing(instance, fn ->
      if finished, do: UnderWay.forget(instance), else: UnderWay.keep(instance, started)
      HalC2.PersistentTerm.put(key, state)
    end)

    receipt = %{instance: instance, status: status, message: message}
    :telemetry.execute([:hal_c2, :provider_updates, :state], %{}, receipt)
    HalC2.Settings.notify_providers()
  end

  # Hands on what the installer is drawing as it runs (`Progress`). It is called in the
  # process reading the output, not the update's own, so the update's process is named
  # with the instance: only that update's state is written.
  defp watching({instance, owner}) do
    interval = Application.get_env(:hal_c2, :provider_update_progress_ms, 1_000)

    hand_on = fn state, stream, data ->
      now = System.monotonic_time(:millisecond)

      {line, state} =
        if stream == :eof,
          do: Progress.flush(state, now),
          else: Progress.take(state, data, now)

      if line, do: progress(instance, owner, line, now)
      state
    end

    {hand_on, Progress.new(interval)}
  end

  # The message of the update `owner` is running for `instance`, changed where it
  # stands. The update is the same one, so what is on disk (`UnderWay`) still holds and
  # is not written again; an update that has ended, or another one's, is left alone.
  defp progress(instance, owner, message, at \\ nil) do
    key = {__MODULE__, instance, :state}

    wrote? =
      writing(instance, fn ->
        case :persistent_term.get(key, nil) do
          %{:owner => ^owner, "status" => "running"} = state ->
            HalC2.PersistentTerm.put(key, %{state | "message" => message})
            true

          _ ->
            false
        end
      end)

    if wrote? do
      # `at` is when the line was taken from the installer's output, which is what a
      # scenario measures the interval between lines on.
      at = at || System.monotonic_time(:millisecond)
      receipt = %{instance: instance, message: message}
      :telemetry.execute([:hal_c2, :provider_updates, :progress], %{at: at}, receipt)
      HalC2.Settings.notify_providers()
    end

    :ok
  end

  defp error(driver, reason),
    do:
      {:error,
       %{
         "_tag" => "ServerProviderUpdateError",
         "provider" => driver,
         "reason" => if(reason == "", do: "The update failed.", else: reason),
         "message" => reason
       }}

  # Extra environment an update runs with. Grok's own updater finds the home
  # its instance uses in the instance's environment; an npm-installed Grok's
  # nested install needs its postinstall allowed or npm 12 skips the step
  # that installs the new binary.
  defp update_env("grok", instance, [_path, "update"]) do
    HalC2.Acp.instance_env(instance) ++
      [{"npm_config_allow_scripts", "@xai-official/grok"}]
  end

  # Every other updater runs with the variables the instance's settings give its
  # provider, its PATH included: a Node only that environment puts on the PATH is
  # the one whose npm updates the install.
  # A standalone Codex's updater finds its install through `CODEX_HOME`, so it runs
  # against the home the install is in: accounts with homes of their own may share one.
  defp update_env("codex", instance, [program, "update"]) do
    env = HalC2.Codex.Home.instance_env(instance)

    case String.split(real_path(program), "/packages/standalone/", parts: 2) do
      [home, _] -> List.keystore(env, "CODEX_HOME", 0, {"CODEX_HOME", home})
      [_] -> env
    end
  end

  defp update_env("codex", instance, _command), do: HalC2.Codex.Home.instance_env(instance)

  defp update_env(_driver, instance, _command),
    do: Enum.to_list(HalC2.Settings.instance_env(instance))

  # The updater for an instance's executable, as argv, or nil.
  defp update_command(_driver, nil, _instance), do: nil

  # mise is asked about first: its launcher can sit where a native installer puts one.
  # A tool mise holds at a chosen version is the user's to move, and so is a script that
  # runs one through `mise x`. A shim or command wrapper is mise itself, so what it runs
  # is only known once mise has said; an install path mise owns says so by itself.
  defp update_command(driver, path, instance) do
    short = @mise_tools[driver]
    known = known_mise(path)

    cond do
      short == nil -> installer_command(driver, path, instance)
      mise_script?(path) -> nil
      mise_shim?(path) -> if known[:tracks], do: ["mise", "upgrade", short]
      mise_install?(path) -> if known[:tracks] != false, do: ["mise", "upgrade", short]
      true -> installer_command(driver, path, instance)
    end
  end

  defp mise_owned?(driver, path),
    do: path != nil and @mise_tools[driver] != nil and (mise_shim?(path) or mise_install?(path))

  # A shim or a command wrapper is a link to `mise` itself, wherever it keeps them.
  defp mise_shim?(path) do
    String.contains?(path, "/mise/shims/") or
      String.contains?(path, "/mise/command-wrappers/") or
      Path.basename(real_path(path), ".exe") == "mise"
  end

  defp mise_install?(path) do
    real = real_path(path)

    String.contains?(real, "/mise/installs/") and
      not String.contains?(real, "/mise/installs/node/")
  end

  # The path is the provider's own executable, which the MC already runs.
  # sobelow_skip ["Traversal.FileModule"]
  defp mise_script?(path) do
    with {:ok, %File.Stat{type: :regular, size: size}} when size <= 16_384 <- File.stat(path),
         {:ok, "#!" <> script} <- File.read(path) do
      Regex.match?(~r/\bmise\s+(x|exec)\b/, script)
    else
      _ -> false
    end
  end

  # Grok updates through `grok update`, which finds the installer that owns
  # the binary — except Homebrew's, which brew upgrades so no second install appears
  # beside it. A binary that cannot be resolved is never handed to an updater.
  defp installer_command("grok", path, instance) do
    cond do
      not File.exists?(real_path(path)) or by_hand?(path) -> nil
      keg = homebrew("grok", path, instance) -> brew_upgrade("grok", keg)
      true -> [path, "update"]
    end
  end

  defp installer_command(driver, path, instance) do
    real = real_path(path)
    package = @packages[driver]
    keg = keg(real)

    cond do
      # Volta installed the package itself and runs it through its shim: Volta updates it.
      package != nil and volta?(path, real, package) ->
        ["volta", "install", package <> "@latest"]

      # A version manager's shim resolves into the manager's own keg (Homebrew's
      # mise): upgrading that keg would update the manager, not the provider.
      keg in @version_managers ->
        nil

      # After mise and Volta, whose own program may live there while what it installs does not.
      by_hand?(path) ->
        nil

      # A global package manager that put the package where it lives owns it.
      package != nil and String.contains?(real, "/.vite-plus/") ->
        [sibling(real, "/.vite-plus/", "bin/vp", "vp"), "install", "-g", package <> "@latest"]

      package != nil and String.contains?(real, "/.bun/install/global/node_modules/") ->
        [sibling(real, "/.bun/", "bin/bun", "bun"), "add", "-g", package <> "@latest"]

      package != nil and String.contains?(real, "/pnpm/global/") and
          String.contains?(real, "/node_modules/") ->
        ["pnpm", "add", "-g", package <> "@latest"]

      # Node installed by Homebrew keeps its global packages in its own keg: npm owns
      # them, not brew.
      package != nil and is_binary(keg) and keg =~ ~r/\Anode(@\d+)?\z/ and
          String.contains?(real, "/lib/node_modules/") ->
        npm_install(real, package)

      homebrew = homebrew(driver, path, instance) ->
        brew_upgrade(driver, homebrew)

      String.contains?(real, "/lib/node_modules/") and package != nil ->
        npm_install(real, package)

      # Chocolatey owns its Claude: `claude update` would install a second copy.
      driver == "claudeAgent" and chocolatey?(real) ->
        nil

      driver == "claudeAgent" and native_claude?(path, real) ->
        [path, "update"]

      driver == "codex" and standalone_codex?(path) ->
        [path, "update"]

      # OpenCode's own installer keeps it in the user's `.opencode/bin`; it upgrades itself,
      # and refuses when it cannot tell for itself that its curl installer put it there.
      # That installer leaves a program: it would write over a script of the user's, which
      # may start an OpenCode something else installed.
      driver == "opencode" and String.contains?(real, "/.opencode/bin/") ->
        if script?(real), do: [path, "upgrade"], else: [path, "upgrade", "--method", "curl"]

      true ->
        nil
    end
  end

  # Whether Claude Code's own installer put it there, which then updates itself: a link in
  # the user's `.local/bin` to a version under `claude/versions` in the data folder, or on
  # Windows the program itself. Any other file at that path is a launcher: `claude update`
  # says it worked and leaves the Claude it starts as it was (upstream #14170).
  defp native_claude?(path, real) do
    String.contains?(real, ["/claude/versions/", "/.local/share/claude/"]) or
      path |> String.replace("\\", "/") |> String.ends_with?("/.local/bin/claude.exe")
  end

  # Reads two bytes of the provider's own program.
  # sobelow_skip ["Traversal.FileModule"]
  defp script?(real),
    do: match?({:ok, "#!"}, File.open(real, [:read, :binary], &IO.binread(&1, 2)))

  # The scripts Volta generates for a package's command on Windows: a `.cmd` for
  # cmd.exe and a Bash script for Git Bash, each a line that hands the call to Volta.
  @volta_scripts [
    "@echo off\nvolta run %~n0 %*",
    ~s|#!/bin/bash\nvolta run "$(basename $0)" "$@"|
  ]

  # Whether `path` is Volta's shim for `package`: a link to `volta-shim`, or a script
  # Volta generated, in the `bin` of a Volta home that holds the package's image.
  defp volta?(path, real, package) do
    home = path |> Path.dirname() |> Path.dirname()

    File.dir?(Path.join([home, "tools", "image", "packages", package])) and
      (Path.basename(real, ".exe") == "volta-shim" or volta_script?(path))
  end

  # The path is the provider's own executable, which the MC already runs.
  # sobelow_skip ["Traversal.FileModule"]
  defp volta_script?(path) do
    with {:ok, %File.Stat{type: :regular, size: size}} when size <= 16_384 <- File.stat(path),
         {:ok, script} <- File.read(path) do
      script = script |> String.replace("\r\n", "\n") |> String.replace_suffix("\n", "")
      script in @volta_scripts
    else
      _ -> false
    end
  end

  # The npm whose global folder holds the package, or nil when none does. A project may be
  # kept in a folder called `lib` and look the same, but for its manifest beside the
  # packages, and a package another one carries is not npm's to update by itself.
  defp npm_install(real, package) do
    with [_, prefix] <- Regex.run(~r{\A(.*)/lib/node_modules/#{Regex.escape(package)}/}, real),
         false <- String.contains?(prefix <> "/", "/node_modules/"),
         false <- File.exists?(Path.join(prefix, "lib/package.json")) do
      npm = Path.join([prefix, "bin", "npm"])
      npm = if File.exists?(npm), do: npm, else: "npm"
      [npm, "install", "-g", "--prefix", prefix, package <> "@latest"]
    else
      _ -> nil
    end
  end

  # The formula or cask a Homebrew keg path belongs to, or nil.
  defp keg(real) do
    case homebrew_path(real) do
      {_prefix, _kind, name} -> name
      nil -> nil
    end
  end

  defp homebrew_path(real) do
    case Regex.run(~r{\A(.*?)/(Cellar|Caskroom)/([^/]+)/}, real) do
      [_, prefix, "Cellar", name] -> {prefix, "--formula", name}
      [_, prefix, "Caskroom", name] -> {prefix, "--cask", name}
      nil -> nil
    end
  end

  # What Homebrew installed the CLI as: `{brew, "--formula" | "--cask", name}`, with the
  # `brew` that holds it, or nil for that when it is not the one an update would run: the
  # first on the PATH of `instance`, whose prefix is the folder over its own (as brew
  # itself has it). nil when Homebrew did not install it, a version manager's shim
  # included, which resolves into the manager's own keg.
  defp homebrew(driver, path, instance) do
    case homebrew_path(real_path(path)) do
      nil ->
        nil

      {_prefix, _kind, name} when name in @version_managers ->
        nil

      # A Grok cask is upgraded by the brew beside it, wherever the PATH leads.
      {prefix, "--cask", name} when driver == "grok" ->
        brew = Path.join(prefix, "bin/brew")
        {if(File.exists?(brew), do: brew), "--cask", name}

      {prefix, kind, name} ->
        brew = on_path("brew", update_env(driver, instance, ["brew"]))
        own = brew && brew |> Path.dirname() |> HalC2.Paths.canonical()
        holds? = own != nil and Path.dirname(own) == HalC2.Paths.canonical(prefix <> "/")
        {if(holds?, do: brew), kind, name}
    end
  end

  defp brew_upgrade(_driver, {nil, _kind, _name}), do: nil
  defp brew_upgrade("grok", {brew, "--cask", name}), do: [brew, "upgrade", "--cask", name]
  defp brew_upgrade(_driver, {_brew, "--cask", name}), do: ["brew", "upgrade", "--cask", name]
  defp brew_upgrade(_driver, {_brew, "--formula", name}), do: ["brew", "upgrade", name]

  # The release Homebrew would install, where the `brew` that holds the CLI is known.
  defp homebrew_release({nil, _kind, _name}, _driver, _instance), do: {:pinned, nil}

  defp homebrew_release({brew, kind, name}, driver, instance) do
    env = update_env(driver, instance, ["brew"])

    {:asked, {:homebrew, brew, kind, name},
     fn ->
       with {:ok, out} <- ask(brew, ["info", "--json=v2", kind, name], env, [0]),
            {:ok, json} <- JSON.decode(out),
            do: homebrew_version(json),
            else: (_ -> :error)
     end}
  end

  defp homebrew_version(%{"formulae" => [%{"versions" => %{"stable" => version}} | _]})
       when is_binary(version),
       do: {:ok, version}

  # A cask that always downloads the newest build calls its version `latest`, which is none
  # to compare with; one with several parts starts with the program's own.
  defp homebrew_version(%{"casks" => [%{"version" => "latest"} | _]}), do: {:ok, nil}

  defp homebrew_version(%{"casks" => [%{"version" => version} | _]}) when is_binary(version),
    do: {:ok, version |> String.split(",") |> hd()}

  defp homebrew_version(_json), do: :error

  # The release pnpm would install: `pnpm outdated` keeps to its `minimumReleaseAge`, and
  # says nothing of a package it has no newer release for, which is then the installed one.
  defp pnpm_release(driver, instance) do
    package = @packages[driver]
    env = update_env(driver, instance, ["pnpm"])

    case on_path("pnpm", env) do
      nil ->
        {:pinned, nil}

      pnpm ->
        {:asked, {{:pnpm, env_id(env)}, pnpm, package}, fn -> pnpm_latest(pnpm, package, env) end}
    end
  end

  # pnpm answers for the registry, home and release age its variables name, so an answer is
  # kept for those it was asked with.
  defp env_id(env), do: :crypto.hash(:sha256, :erlang.term_to_binary(Enum.sort(env)))

  defp pnpm_latest(pnpm, package, env) do
    with {:ok, out} <- ask(pnpm, ["outdated", "-g", "--format", "json", package], env, [0, 1]),
         {:ok, newer} when newer != %{} <- JSON.decode(if(out == "", do: "{}", else: out)) do
      case newer do
        %{^package => %{"latest" => version}} when is_binary(version) -> {:ok, version}
        _ -> :error
      end
    else
      {:ok, _none} -> pnpm_installed(pnpm, package, env)
      _ -> :error
    end
  end

  defp pnpm_installed(pnpm, package, env) do
    with {:ok, out} <- ask(pnpm, ["ls", "-g", "--json", "--depth", "0", package], env, [0]),
         {:ok, [_ | _] = folders} <- JSON.decode(out),
         version when is_binary(version) <-
           Enum.find_value(folders, &get_in(&1, ["dependencies", package, "version"])) do
      {:ok, version}
    else
      _ -> :error
    end
  end

  # From 10.4 pnpm runs a package's install script when the command names the package, and
  # from 10 not otherwise.
  defp pnpm_allows?(driver, instance) do
    version = heard(pnpm_version(driver, instance))
    is_binary(version) and not newer?("10.4.0", version)
  end

  defp pnpm_version(driver, instance) do
    env = update_env(driver, instance, ["pnpm"])

    case on_path("pnpm", env) do
      nil ->
        {:pinned, nil}

      pnpm ->
        {:asked, {{:pnpm_version, env_id(env)}, pnpm},
         fn ->
           with {:ok, version} <- ask(pnpm, ["--version"], env, [0]),
                true <- plain_release?(version),
                do: {:ok, version},
                else: (_ -> :error)
         end}
    end
  end

  # What an installer printed when it exited with one of `codes`, within ten seconds
  # (`:installer_lookup_timeout`); list args, no shell. The program is one found on the
  # PATH of the update, or the proven `<prefix>/bin/brew`.
  defp ask(program, args, env, codes) do
    timeout = Application.get_env(:hal_c2, :installer_lookup_timeout, 10_000)

    case HalC2.Command.run(program, args, env: env, timeout: timeout) do
      {:ok, %{code: code, stdout: out}} ->
        if code in codes, do: {:ok, String.trim(out)}, else: :error

      {:error, _} ->
        :error
    end
  end

  # `rel` under the folder of `real` that `marker` names, when that file exists there,
  # else the bare `name` for the PATH.
  defp sibling(real, marker, rel, name) do
    root = hd(String.split(real, marker)) <> String.trim_trailing(marker, "/")
    candidate = Path.join(root, rel)
    if File.exists?(candidate), do: candidate, else: name
  end

  # The npm install of `command` pinned to `version`, or nil when the installer
  # cannot pin one (Homebrew and self-updaters only reach the latest).
  defp targeted([_npm, "install", "-g", "--prefix", _prefix, package] = command, version) do
    if plain_release?(version),
      do: List.replace_at(command, 5, String.replace_suffix(package, "@latest", "@" <> version))
  end

  defp targeted(_command, _version), do: nil

  defp plain_release?(version),
    do: is_binary(version) and Regex.match?(~r/\A\d+\.\d+\.\d+\z/, version)

  # One with a prerelease or build part too, such as `2.0.0-beta.1`.
  defp release?(version) do
    part = "[0-9A-Za-z-]+(\\.[0-9A-Za-z-]+)*"

    is_binary(version) and
      Regex.match?(~r/\A\d+\.\d+\.\d+(-#{part})?(\+#{part})?\z/, version)
  end

  defp real_path(path) do
    case :file.read_link_all(path) do
      {:ok, target} -> real_path(Path.expand(to_string(target), Path.dirname(path)))
      _ -> path
    end
  end

  @doc """
  The executable instance `instance` of `driver` updates, or nil. An OpenCode instance
  runs its `binaryPath`, else the installed `opencode` (`HalC2.ProviderCli`).
  """
  def executable(driver, instance)

  def executable(driver, instance) when driver in ["codex", "claudeAgent"] do
    command =
      if driver == "codex",
        do: HalC2.Codex.Installation.command(instance),
        else: HalC2.Claude.Provider.command(instance)

    case command do
      [command | _] -> installed(instance, command)
      _ -> nil
    end
  end

  def executable("opencode", instance) do
    case HalC2.Acp.binary_path(instance) do
      nil ->
        nil

      path ->
        if Path.type(path) == :absolute,
          do: HalC2.ProviderCli.target(instance, path),
          else: installed(instance, path)
    end
  end

  # A Grok binary that cannot be resolved updates by hand: no executable.
  def executable("grok", instance) do
    case HalC2.Acp.binary_path(instance) do
      nil -> nil
      path -> installed(instance, path)
    end
  end

  def executable("pi", instance) do
    case HalC2.Acp.binary_path(instance) do
      nil -> nil
      path -> installed(instance, path)
    end
  end

  def executable(_driver, _instance), do: nil

  # The CLI itself, past an Omarchy dispatcher: what an installer put there.
  defp installed(instance, command) do
    path = System.find_executable(command)
    path && HalC2.ProviderCli.target(instance, path)
  end

  # Provider entries cache the version of each executable; an update makes the
  # updated one's stale, and only that one is read again. OpenCode's is read again from
  # a throwaway session of the CLI on disk; its running sessions keep the version they
  # started with.
  defp forget_version(driver, instance, _path) when driver in ["opencode", "grok", "pi"],
    do: HalC2.Acp.reload(instance)

  defp forget_version(driver, _instance, path) do
    module = %{"codex" => HalC2.Codex.Provider, "claudeAgent" => HalC2.Claude.Provider}[driver]

    if module do
      versions = :persistent_term.get({module, :version}, %{})
      HalC2.PersistentTerm.put({module, :version}, Map.delete(versions, path))
    end

    :ok
  end

  # Whether the provider said which version it is when it was last asked.
  defp version_known?(driver, instance, path) do
    version =
      case driver do
        "codex" -> :persistent_term.get({HalC2.Codex.Provider, :version}, %{})[path]
        "claudeAgent" -> :persistent_term.get({HalC2.Claude.Provider, :version}, %{})[path]
        _ -> :persistent_term.get({HalC2.Acp, instance, :version}, nil)
      end

    is_binary(version) and version != "unknown"
  end

  # The latest release as last read, starting a read when it is missing or stale. A
  # read that found nothing counts as a read: it is tried again once it is stale too.
  defp latest(driver, update) do
    case :persistent_term.get({__MODULE__, driver}, nil) do
      {version, read_at} ->
        if System.monotonic_time(:millisecond) - read_at > @ttl, do: refresh(driver, update)
        version

      nil ->
        refresh(driver, update)
        nil
    end
  end

  defp checked_at(driver), do: :persistent_term.get({__MODULE__, driver, :checked_at}, nil)

  # Reads the latest release now and keeps it; answers it, or nil when the read found
  # nothing (which keeps what an earlier read found, and when this one tried).
  defp read_latest(driver, update) do
    package = @packages[driver]
    now = System.monotonic_time(:millisecond)

    case package && lookup_latest(package, update) do
      failed when failed in [nil, :npm_failed] ->
        {last, _} = :persistent_term.get({__MODULE__, driver}, {nil, now})
        HalC2.PersistentTerm.put({__MODULE__, driver}, {last, now})

        if failed == :npm_failed,
          do: Logger.warning("Configured npm version lookup failed for #{package}")

        nil

      version ->
        HalC2.PersistentTerm.put({__MODULE__, driver}, {version, now})

        HalC2.PersistentTerm.put(
          {__MODULE__, driver, :checked_at},
          HalC2.Orchestration.Entities.now()
        )

        version
    end
  end

  defp refresh(driver, update) do
    package = @packages[driver]
    key = {__MODULE__, driver, :reading}

    if package && Application.get_env(:hal_c2, :provider_update_checks, true) &&
         :persistent_term.get(key, false) == false do
      HalC2.PersistentTerm.put(key, true)

      Task.start(fn ->
        try do
          read_latest(driver, update)
        after
          HalC2.PersistentTerm.put(key, false)
          # Found or not, the read ended, and open clients hear so.
          HalC2.Settings.notify_providers()
        end
      end)
    end
  end

  # npm owns the registry, scoped auth and proxy the machine is set up with, so the
  # npm on the MC's PATH is asked, at the install's prefix when npm installed it. When
  # it cannot say, the public registry is not asked behind its back; without npm, it
  # is (`:npm_registry_url` stands in for it in tests), and the whole answer must arrive
  # within four seconds (`:npm_registry_timeout`), not just its headers.
  defp lookup_latest(package, update) do
    case System.find_executable("npm") do
      nil -> registry_latest(package)
      npm -> npm_latest(npm, package, update)
    end
  end

  # A global install's latest is what `npm outdated` at its prefix says: unlike
  # `npm view`, it honours `min-release-age` and `before`, so only a release npm would
  # install is offered. An empty answer means the installed release is the newest
  # eligible one. An npm that cannot say leaves it unknown, never the registry's tag.
  defp npm_latest(npm, package, [_npm, "install", "-g", "--prefix", prefix, _package]) do
    task =
      Task.async(fn ->
        case run_json([npm, "outdated", "-g", "--prefix", prefix, "--json", package], [], [0, 1]) do
          {:ok, %{^package => %{"latest" => version}}}
          when is_binary(version) and version != "" ->
            version

          {:ok, empty} when empty == %{} ->
            ls = [npm, "ls", "-g", "--prefix", prefix, "--json", "--depth", "0", package]

            case run_json(ls, [], [0]) do
              {:ok, %{"dependencies" => %{^package => %{"version" => version}}}}
              when is_binary(version) and version != "" ->
                version

              _ ->
                nil
            end

          _ ->
            nil
        end
      end)

    case Task.yield(task, 20_000) || Task.shutdown(task, :brutal_kill) do
      {:ok, version} when is_binary(version) -> version
      _ -> :npm_failed
    end
  end

  defp npm_latest(npm, package, _update) do
    task =
      Task.async(fn ->
        case run_json([npm, "view", "--global", "--json", package <> "@latest", "version"], [], [
               0
             ]) do
          {:ok, version} when is_binary(version) and version != "" -> version
          {:ok, [version]} when is_binary(version) and version != "" -> version
          _ -> nil
        end
      end)

    case Task.yield(task, 10_000) || Task.shutdown(task, :brutal_kill) do
      {:ok, version} when is_binary(version) -> version
      _ -> :npm_failed
    end
  end

  # What `argv` printed as JSON when it exited with one of `statuses` (npm outdated
  # exits 1 for an outdated package); no shell, nothing on stderr kept.
  defp run_json(argv, env, statuses) do
    with {:ok, text} <- run_text(argv, env, statuses),
         {:ok, json} <- JSON.decode(String.trim(text)) do
      {:ok, json}
    else
      _ -> :error
    end
  end

  defp run_text(argv, env, statuses) do
    argv
    |> Exile.stream(
      stderr: :disable,
      ignore_epipe: true,
      env: HalC2.Subprocess.Env.overlay(env)
    )
    |> Enum.reduce({[], nil}, fn
      {:exit, status}, {out, _} -> {out, status}
      data, {out, status} when is_binary(data) -> {[out, data], status}
      _, acc -> acc
    end)
    |> case do
      {out, {:status, status}} ->
        if status in statuses, do: {:ok, IO.iodata_to_binary(out)}, else: :error

      _ ->
        :error
    end
  rescue
    _ -> :error
  end

  defp registry_latest(package) do
    base = Application.get_env(:hal_c2, :npm_registry_url, "https://registry.npmjs.org")
    url = ~c"#{base}/#{String.replace(package, "/", "%2F")}/latest"

    case :httpc.request(
           :get,
           {url, []},
           [timeout: Application.get_env(:hal_c2, :npm_registry_timeout, 4_000)] ++ ssl(url),
           body_format: :binary
         ) do
      {:ok, {{_, 200, _}, _, body}} ->
        case JSON.decode(body) do
          {:ok, %{"version" => version}} when is_binary(version) -> version
          _ -> nil
        end

      _ ->
        nil
    end
  rescue
    _ -> nil
  end

  defp ssl(~c"https://" ++ _), do: [ssl: :httpc.ssl_verify_host_options(true)]
  defp ssl(_url), do: []

  # Plain dotted numbers are compared part by part, so Chocolatey's two- and four-part
  # versions (NuGet's) read too; anything else as semver, which `Version` cannot be
  # asked to do: it rejects a numeric prerelease identifier past 53 bits.
  @doc false
  def newer?(latest, current) do
    with {:ok, {core, pre}} <- version_key(latest),
         {:ok, {other, other_pre}} <- version_key(current) do
      cond do
        core != other -> core > other
        # A release outranks its prereleases; below that, identifiers decide.
        pre == [] -> other_pre != []
        other_pre == [] -> false
        true -> compare_pre(pre, other_pre) == :gt
      end
    else
      _ -> false
    end
  end

  # `{numeric core padded to four parts, prerelease identifiers}` whichever form the
  # text has, so dotted and semver versions share one total order: core first, then
  # prerelease.
  defp version_key(text) do
    case numbers(text) do
      [_ | _] = parts ->
        {:ok, {padded(parts), []}}

      [] ->
        with {:ok, {{major, minor, patch}, pre}} <- parse_semver(text),
             do: {:ok, {padded([major, minor, patch]), pre}}
    end
  end

  @semver ~r/\A(\d+)\.(\d+)\.(\d+)(?:-([0-9A-Za-z.-]+))?(?:\+[0-9A-Za-z.-]+)?\z/

  # `{core, prerelease identifiers}`: a numeric identifier is an integer of any size.
  @doc false
  def parse_semver(text) when is_binary(text) do
    with [_, major, minor, patch | rest] <- Regex.run(@semver, text),
         {:ok, pre} <- prerelease(rest) do
      {:ok, {{String.to_integer(major), String.to_integer(minor), String.to_integer(patch)}, pre}}
    else
      _ -> :error
    end
  end

  def parse_semver(_text), do: :error

  @doc false
  def print_semver({{major, minor, patch}, pre}) do
    "#{major}.#{minor}.#{patch}" <> if(pre == [], do: "", else: "-" <> Enum.join(pre, "."))
  end

  defp prerelease([pre]) when pre != "" do
    ids = String.split(pre, ".")

    if Enum.all?(ids, &(&1 != "" and not (&1 =~ ~r/\A0\d/))),
      do: {:ok, Enum.map(ids, &if(&1 =~ ~r/\A\d+\z/, do: String.to_integer(&1), else: &1))},
      else: :error
  end

  defp prerelease(_none), do: {:ok, []}

  # Both lists are non-empty at the top (`newer?/2` settles release vs prerelease).
  # Identifiers go left to right, numbers below text, text by code point (the byte order
  # of its UTF-8), a prefix below what extends it.
  defp compare_pre([], []), do: :eq
  defp compare_pre([], _), do: :lt
  defp compare_pre(_, []), do: :gt
  defp compare_pre([same | a], [same | b]), do: compare_pre(a, b)
  defp compare_pre([a | _], [b | _]) when is_integer(a) and is_binary(b), do: :lt
  defp compare_pre([a | _], [b | _]) when is_binary(a) and is_integer(b), do: :gt
  defp compare_pre([a | _], [b | _]), do: if(a > b, do: :gt, else: :lt)

  defp numbers(version) when is_binary(version) do
    if version =~ ~r/\A\d+(\.\d+){1,3}\z/,
      do: version |> String.split(".") |> Enum.map(&String.to_integer/1),
      else: []
  end

  defp numbers(_version), do: []

  defp padded(parts), do: parts ++ List.duplicate(0, 4 - length(parts))
end

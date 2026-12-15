defmodule Mix.Tasks.HalC2.Upgrade do
  @shortdoc "Moves running MCs to this checkout's code"
  @moduledoc """
  Upgrades running MCs from this checkout, in place where the change allows
  (`HalC2.Upgrade`):

      mix hal_c2.upgrade MC [MC ...] [--cookie COOKIE]
      mix hal_c2.upgrade --dev [MC ...] [--cookie COOKIE]
      mix hal_c2.upgrade --release [--root ROOT]

  Without `--dev`, builds the prod release and its bundle, sends the bundle to the
  first MC, and has each named MC update to it; the others fetch it over HTTP
  from a peer that already has it. MCs must run a release under `bin/hal-c2-service` for changes that
  need a restart.

  With `--dev`, compiles and has MCs run from source (`mix run`) load what
  changed. Without MC names that is the MC `mix hal_c2.server` runs on this machine
  (`mise run mc:reload`), reached over its HTTP port with its access token, so it
  needs no distribution; it loads this checkout's build even when it was started
  from another checkout or worktree.

  With `--release`, builds the prod release under this commit's local version and has the
  installed MC on this machine update to it (`mise run mc:reload --release`), over
  its HTTP port with its access token as well. That MC is the one in the user's
  `hal-c2` profile, or the one in `HAL_C2_MC_HOME` (the MC's own directory) when that is
  set. `--root ROOT` replaces both: it names the root the installed MC runs with as
  `HAL_C2_HOME` (the XDG directories under it hold the MC's files), never a `HAL_C2_MC_HOME`
  directory, and must be absolute and outside the old homes (`~/.t3`, `~/.hal-c2`). The MCs clustered with
  it update to the build too, whatever their platform, when it only changes code.

  Named MCs are reached from a hidden short-name node started with `--cookie`, so
  they must run with plain distribution (`elixir --sname ... -S mix hal_c2.server`).
  A cluster's MCs (`HalC2.Cluster`) admit only their members' certificates; update
  them from a client instead.
  """

  use Mix.Task

  @chunk 256 * 1024

  @impl true
  def run(args) do
    {opts, mcs} =
      OptionParser.parse!(args,
        strict: [dev: :boolean, release: :boolean, cookie: :string, root: :string]
      )

    mcs = Enum.map(mcs, &String.to_atom/1)

    cond do
      opts[:root] && !(opts[:release] && mcs == []) ->
        Mix.raise("--root names the root of the installed MC: use it with --release alone")

      opts[:release] && mcs != [] ->
        Mix.raise("--release updates the installed MC on this machine; name no MCs with it")

      opts[:release] && mcs == [] ->
        # Before the build, so a root that names no installed MC fails at once.
        Mix.Task.run("app.config")

        home =
          case installed_home(opts[:root], Application.get_env(:hal_c2, :home)) do
            {:ok, home} -> home
            {:error, reason} -> Mix.raise(reason)
          end

        case installed_record(home) do
          {:ok, _base, _token} -> :ok
          {:error, reason} -> Mix.raise(reason)
        end

        # The commit's version, as `mise run release:mc` builds it: an MC refuses the
        # version it already runs.
        build(local_version())
        local_release(Mix.Tasks.HalC2.Bundle.bundle(), home)

      opts[:dev] && mcs == [] ->
        Mix.Task.run("compile")
        local()

      mcs == [] ->
        Mix.raise("Name the MCs to upgrade, e.g. hal_c2_a@my-mac")

      opts[:dev] ->
        Mix.Task.run("compile")
        connect(mcs, opts[:cookie])
        dev(mcs)

      true ->
        # A build from this checkout carries its local version (as
        # `--release` builds), so MCs take it from whoever has it without
        # a release signature; an operator who sets `HAL_C2_MC_VERSION`
        # names the build instead, and a published-looking name is then
        # treated as one (`HalC2.Upgrade.Source`).
        build(System.get_env("HAL_C2_MC_VERSION") || local_version())
        connect(mcs, opts[:cookie])
        release(mcs, Mix.Tasks.HalC2.Bundle.bundle())
    end
  end

  # This commit's local version, as `mise run release:mc` stamps it.
  defp local_version do
    {version, 0} = System.cmd(Path.expand("scripts/local-version"), [])
    String.trim(version)
  end

  defp build(version) do
    # Earlier builds leave their lib/hal_c2-<version> behind, and the bundle packs all of lib/.
    # Mix does not recompile the app when only HAL_C2_MC_VERSION changes, so its .app would
    # keep an earlier version: its build goes too when it was another version's.
    File.rm_rf!("_build/prod/rel/hal_c2")

    if built_version("_build/prod/lib/hal_c2") != version,
      do: File.rm_rf!("_build/prod/lib/hal_c2")

    case System.cmd("mix", ~w(release --overwrite),
           env: [{"MIX_ENV", "prod"}, {"HAL_C2_MC_VERSION", version}],
           into: IO.stream(),
           stderr_to_stdout: true
         ) do
      {_, 0} ->
        :ok

      {_, status} ->
        # Its own output, above, says why; nothing was installed.
        Mix.raise(
          "building the release failed (mix release exited #{status}); the MC is unchanged"
        )
    end
  end

  defp dev(mcs) do
    for mc <- mcs do
      case :erpc.call(mc, HalC2.Upgrade, :reload_checkout, [], 60_000) do
        {:ok, %{changed: changed, needs_restart: restart} = report} ->
          loaded(mc, Enum.map(changed, &inspect/1), Enum.map(restart, &inspect/1))
          lingering(mc, Enum.map(report[:lingering] || [], &inspect/1))

        {:error, reason} ->
          Mix.shell().error("#{mc}: #{HalC2.Upgrade.Release.describe(reason)}")
      end
    end
  end

  # The MC this checkout runs, through `POST /api/dev/reload`.
  defp local do
    Mix.Task.run("app.config")
    {:ok, _} = Application.ensure_all_started(:inets)

    # The token goes only to a listener that proves it holds it.
    {base, token} =
      case HalC2.Web.local_mc() do
        {:ok, base, token} -> {base, token}
        {:error, message} -> Mix.raise(message)
      end

    # This checkout's build, so an MC started from another checkout moves to it.
    body = JSON.encode!(%{"build" => Mix.Project.build_path()})

    request =
      {~c"#{base}/api/dev/reload", [{~c"authorization", ~c"Bearer #{token}"}],
       ~c"application/json", body}

    case :httpc.request(:post, request, [timeout: 60_000], body_format: :binary) do
      {:ok, {{_, 200, _}, _, body}} ->
        report = JSON.decode!(body)
        loaded(base, report["changed"], report["needsRestart"])
        lingering(base, report["lingering"] || [])

      {:ok, {{_, 404, _}, _, _}} ->
        Mix.raise("The MC at #{base} runs from a release; update it with --release")

      {:ok, {{_, 409, _}, _, body}} ->
        Mix.raise("#{base}: #{JSON.decode!(body)["reason"]}")

      {:ok, {{_, status, _}, _, _}} ->
        Mix.raise("#{base} answered #{status}; is it an MC from another home?")

      {:error, _} ->
        Mix.raise("No MC answers at #{base}; start one with `mise run mc`")
    end
  end

  @doc false
  # The `:home` spec (`HalC2.Paths`) of the installed MC `--release` reaches, from `--root`
  # and the home this checkout is configured with: `{:ok, spec}` or `{:error, reason}`.
  # A root typed for this run is refused where `HalC2.Paths` would fall back to the
  # default profile. Without one, a checkout's own home is the dev profile, and the
  # installed MC's is the user's; a `HAL_C2_MC_HOME` names the installed MC as well.
  def installed_home(root, configured, user_home \\ HalC2.Paths.user_home())

  def installed_home(nil, :dev, _user_home), do: {:ok, nil}
  def installed_home(nil, configured, _user_home), do: {:ok, configured}

  # `HalC2.Paths` only refuses an old home itself as a root; a root typed here is refused
  # inside one too, the rule it keeps for an MC's own directory. `root?/3` is lexical,
  # so the root is also checked by where its links land: its longest existing prefix
  # resolved (a not-yet-created root inside a link to an old home is still refused
  # here, not later as "no MC has run"), and against the old homes resolved the same
  # way (a root naming the real target of a linked `~/.t3` is inside it).
  def installed_home(root, _configured, user_home) do
    checked = resolved(String.trim(root))

    if HalC2.Paths.root?(root, :mc, user_home) and
         HalC2.Paths.root?(checked, :mc, user_home) and
         not inside_resolved_legacy?(checked, user_home),
       do: {:ok, {:root, String.trim(root)}},
       else:
         {:error,
          "--root #{inspect(root)} is not an absolute HAL_C2_HOME root outside ~/.t3 and ~/.hal-c2"}
  end

  # The path with every link of its longest existing prefix resolved; a tail
  # that does not exist yet is carried over unresolved.
  defp resolved(path) do
    expanded = Path.expand(path)

    case HalC2.Paths.real(expanded) do
      {:ok, real} ->
        real

      _ ->
        parent = Path.dirname(expanded)

        if parent == expanded,
          do: expanded,
          else: Path.join(resolved(parent), Path.basename(expanded))
    end
  end

  defp inside_resolved_legacy?(checked, user_home) do
    Enum.any?(HalC2.Paths.legacy_names(), fn name ->
      case HalC2.Paths.real(Path.join(user_home, name)) do
        {:ok, legacy} -> at_or_under?(checked, legacy)
        _ -> false
      end
    end)
  end

  defp at_or_under?(path, dir) do
    parts = Path.split(dir)
    Enum.take(Path.split(path), length(parts)) == parts
  end

  @doc false
  # The version an app's build was compiled as, or nil when there is none. mise-tasks/release/mc
  # reads it the same way (`file:consult/1`); change both together.
  def built_version(lib) do
    case :file.consult(Path.join([lib, "ebin", "#{Path.basename(lib)}.app"])) do
      {:ok, [{:application, _, props}]} -> props[:vsn] && to_string(props[:vsn])
      _ -> nil
    end
  end

  @doc false
  # The installed MC's address and access token at `home`, as its runtime record and
  # token file name them: `{:ok, base, token}` or `{:error, reason}` when no MC has
  # run there. `--release` checks this before building, so a root that names no
  # installed MC fails at once.
  def installed_record(home, env \\ System.get_env(), user_home \\ HalC2.Paths.user_home()) do
    dirs = HalC2.Paths.mc_dirs(home, env, user_home)
    record_path = Path.join(dirs.state, "server-runtime.json")
    token_path = Path.join(dirs.data, "access-token")

    # Only a missing file means no MC has run here; a broken one is named, so
    # the developer fixes the file instead of second-guessing `--root`.
    missing = fn path ->
      "No installed MC has run here (no #{path}); if it keeps its files under a " <>
        "HAL_C2_HOME root, pass --release --root <that root>"
    end

    with {:ok, record} <- read_installed(record_path, missing),
         {:ok, base} <- decode_record(record, record_path),
         {:ok, token} <- read_installed(token_path, missing) do
      {:ok, base, String.trim(token)}
    end
  end

  defp read_installed(path, missing) do
    case File.read(path) do
      {:ok, _} = read -> read
      {:error, :enoent} -> {:error, missing.(path)}
      {:error, reason} -> {:error, "Could not read #{path}: #{:file.format_error(reason)}"}
    end
  end

  defp decode_record(record, path) do
    case JSON.decode(record) do
      {:ok, %{"origin" => base}} when is_binary(base) ->
        {:ok, base}

      {:ok, _} ->
        {:error, "#{path} does not name the MC's address (no \"origin\")"}

      {:error, reason} ->
        {:error, "Could not decode #{path}: #{inspect(reason)}"}
    end
  end

  # The installed MC on this machine, through `POST /api/dev/reload` with a bundle.
  defp local_release(path, home) do
    {:ok, _} = Application.ensure_all_started(:inets)

    with {:ok, record_base, token} <- installed_record(home),
         {:ok, base} <- proved(record_base, token, path, home) do
      # The operator chose this checkout's build: moving back to it, from a
      # worktree behind the installed one, is the explicit choice the gate asks for.
      body =
        JSON.encode!(%{
          "bundle" => path,
          "version" => manifest(path)["version"],
          "allowDowngrade" => true
        })

      request =
        {~c"#{base}/api/dev/reload", [{~c"authorization", ~c"Bearer #{String.trim(token)}"}],
         ~c"application/json", body}

      # The MC bounds each stage of the update; a long one is waited for.
      case :httpc.request(:post, request, [timeout: :infinity], body_format: :binary) do
        {:ok, {{_, 200, _}, _, body}} ->
          result = JSON.decode!(body)
          Mix.shell().info("#{base}: #{result["method"]} to #{result["targetVersion"]}")

          for %{"mc" => mc, "outcome" => outcome} <- result["members"] || [],
              do: Mix.shell().info("#{mc}: #{outcome}")

        {:ok, {{_, 409, _}, _, body}} ->
          Mix.raise("#{base}: #{JSON.decode!(body)["reason"]}")

        {:ok, {{_, 404, _}, _, _}} ->
          Mix.raise(
            "The MC at #{base} runs from a checkout, or a release too old to update this way"
          )

        {:ok, {{_, status, _}, _, _}} ->
          Mix.raise("#{base} answered #{status}; is it an MC from another home?")

        {:error, _} ->
          Mix.raise("No MC answers at #{base}; is the installed MC running?")
      end
    else
      {:error, reason} -> Mix.raise(reason)
    end
  end

  # The installed MC at `record_base`, over loopback once it proves it holds `token`,
  # so the token never goes to another program holding its port. One bound to a single
  # non-loopback address is not reached this way (`HalC2.Web.loopback_host/1`). One
  # from before the proof is pointed at the single-file MC built beside `bundle`
  # (`mix hal_c2.bundle`), not the one it was installed from: run, it unpacks this
  # release into the MC's home, and `install` rewrites the service to run it.
  @doc false
  def proved(record_base, token, bundle, home) do
    %URI{host: host, port: port} = URI.parse(record_base)

    case HalC2.Web.loopback_host(host) do
      nil ->
        {:error, "The installed MC listens on #{host} only; a local tool reaches it on loopback"}

      loopback ->
        base = "http://#{loopback}:#{port}"

        case HalC2.Web.prove(base, token) do
          :ok ->
            {:ok, base}

          :predates ->
            # The single file installs into the home its environment names, as the MC does.
            env =
              case home do
                {:root, root} -> "HAL_C2_HOME=#{shell_quote(root)} "
                {:mc, dir} -> "HAL_C2_MC_HOME=#{shell_quote(dir)} "
                _ -> ""
              end

            single = shell_quote(String.replace_suffix(bundle, ".tar.gz", ""))

            {:error,
             "The installed MC at #{base} predates the proof local tools ask for before " <>
               "sending its token, so it cannot be upgraded in place this once. Install " <>
               "this build as its service instead: `#{env}#{single} install`"}

          :error ->
            {:error, "No installed MC answers at #{base} with the token under its home"}
        end
    end
  end

  # `path` as one shell word, so a printed command still runs when copied.
  defp shell_quote(path), do: "'" <> String.replace(path, "'", ~S('\'')) <> "'"

  defp loaded(mc, changed, restart) do
    Mix.shell().info("#{mc}: upgraded #{length(changed)} modules in place")
    if restart != [], do: Mix.shell().info("#{mc}: restart for #{Enum.join(restart, ", ")}")
  end

  # Old code a process still runs is purged once it leaves it; an upgrade that would
  # load the module again first is refused (`HalC2.Upgrade.Release`).
  defp lingering(_mc, []), do: :ok

  defp lingering(mc, modules) do
    Mix.shell().info(
      "#{mc}: old code of #{Enum.join(modules, ", ")} is still running; " <>
        "it goes once those processes leave it, and the next upgrade of them waits for that"
    )
  end

  @doc false
  # Sends the bundle at `path` to the MCs (`roll_out/2`) and prints each reply.
  def release(mcs, path) do
    for {mc, reply} <- roll_out(mcs, path) do
      case reply do
        {:ok, result} ->
          Mix.shell().info("#{mc}: #{result["method"]} to #{result["targetVersion"]}")

        {:error, %{"reason" => reason}} ->
          Mix.shell().error("#{mc}: #{reason}")
      end
    end
  end

  @doc """
  Sends the bundle at `path` to the first of `mcs` and has each update to it, in
  order; the others fetch it from a peer that has it. Returns each MC's reply.
  """
  def roll_out([first | _] = mcs, path) do
    manifest = manifest(path)
    version = manifest["version"]
    send_bundle(first, version, manifest["platform"], path)

    for mc <- mcs do
      # The operator named this exact bundle on the command line: rolling back
      # to it is the explicit choice the RPC gate asks for.
      input = [%{"targetVersion" => version, "allowDowngrade" => true}]
      {mc, :erpc.call(mc, HalC2.Upgrade, :update, input, :infinity)}
    end
  end

  defp send_bundle(mc, version, platform, path) do
    :ok = :erpc.call(mc, HalC2.Upgrade.Source, :receive_part, [version, platform, :begin])

    path
    |> File.stream!(@chunk)
    |> Enum.each(fn data ->
      :ok =
        :erpc.call(mc, HalC2.Upgrade.Source, :receive_part, [version, platform, {:chunk, data}])
    end)

    # The bundle's release signature, when it was signed beside it. An MC
    # from before signatures knows no such piece and refuses it, which
    # costs nothing: it would not have checked one either.
    case File.read(path <> ".minisig") do
      {:ok, signature} ->
        try do
          :erpc.call(mc, HalC2.Upgrade.Source, :receive_part, [
            version,
            platform,
            {:minisig, signature}
          ])
        catch
          _, _ -> :ignored
        end

      _ ->
        :ok
    end

    sum = (path <> ".sha256") |> File.read!() |> String.split() |> List.first()

    :ok =
      :erpc.call(mc, HalC2.Upgrade.Source, :receive_part, [version, platform, {:finish, sum}])
  end

  defp manifest(path) do
    {:ok, files} = :erl_tar.extract(String.to_charlist(path), [:compressed, :memory])

    Enum.find_value(files, fn {name, data} ->
      if String.ends_with?(to_string(name), "upgrade.json"), do: JSON.decode!(data)
    end)
  end

  defp connect(mcs, cookie) do
    unless Node.alive?() do
      name = :"hal_c2_upgrade#{System.unique_integer([:positive])}"
      {:ok, _} = Node.start(name, name_domain: :shortnames, hidden: true)
    end

    if cookie, do: Node.set_cookie(String.to_atom(cookie))

    for mc <- mcs, do: Node.connect(mc) || Mix.raise("Could not reach #{mc}")
  end
end

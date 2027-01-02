defmodule HalC2.MixProject do
  use Mix.Project

  def project do
    [
      app: :hal_c2,
      # MCs carry the HAL-C2 version, so clients compare them like any server.
      version: hal_c2_version(),
      elixir: "~> 1.20",
      start_permanent: Mix.env() == :prod,
      elixirc_paths: elixirc_paths(Mix.env()),
      # The property tests are GPL-3.0 (prop/LICENSE), so they live apart from the MIT
      # suite and run in their own environment: `mix prop`. The Maude proofs run in
      # theirs too, so neither Maude nor ex_maude reaches the MC: `mix proof`.
      test_paths: test_paths(Mix.env()),
      # Step definitions are Cucumber glue, loaded by test_helper.exs, and fixtures are
      # plugin sources the tests copy: neither is a test file.
      test_ignore_filters: [~r{^test/steps/}, ~r{^test/fixtures/}],
      # PropCheck opens this as it starts, before `prop/test_helper.exs` puts the MC's own
      # store in its place; one per OS process, so two runs never open the same one.
      propcheck: [
        counter_examples: Path.join(System.tmp_dir!(), "hal-c2-propcheck-#{System.pid()}.dets")
      ],
      aliases: [
        "propcheck.clean": fn _ -> File.rm_rf!("_build/propcheck") end,
        features: &features/1,
        prop: &prop/1,
        proof: &proof/1,
        "hal_c2.openshell": &openshell/1,
        # Mix prunes the code paths of a `runtime: false` dep's own deps from its tasks
        # (mix_audit's YAML parser, Sobelow's JSON encoder) unless `loadpaths` ran first.
        "deps.audit": ["loadpaths", "deps.audit"],
        "sobelow.check": ["loadpaths", "run --no-start --no-compile scripts/sobelow_check.exs"]
      ],
      deps: deps(),
      releases: [
        hal_c2: [
          include_executables_for: [:unix, :windows],
          # The release handler (`HalC2.Upgrade.Release`), started at the first update.
          applications: [sasl: :load],
          strip_beams: true,
          steps: [
            :assemble,
            &stage_cursor_acp/1,
            &stage_native_helpers/1,
            &stage_bundled_plugins/1,
            &stage_bundled_templates/1,
            &write_upgrade_manifest/1
          ]
        ]
      ]
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(:prop), do: ["lib", "test/support", "prop/support"]
  defp elixirc_paths(:proof), do: ["lib", "test/support", "proof/support"]
  defp elixirc_paths(_), do: ["lib"]

  defp test_paths(:prop), do: ["prop"]
  defp test_paths(:proof), do: ["proof"]
  defp test_paths(_), do: ["test"]

  def cli,
    do: [
      preferred_envs: [
        features: :test,
        "features.ambiguous": :test,
        "features.compile": :test,
        prop: :prop,
        proof: :proof
      ]
    ]

  def application do
    [
      extra_applications: [:logger, :inets, :ssl, :public_key, :xmerl],
      mod: {HalC2.Application, []}
    ]
  end

  defp deps do
    [
      {:bandit, "~> 1.12"},
      # Runs only HAL-C2's own checks (.credo.exs, credo/): `mix credo`.
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:cucumber, path: "vendor/cucumber", only: [:test, :prop, :proof]},
      # Drives the Maude model checker for the proofs in proof/ only: never compiled into
      # the MC. Maude itself is a separate GPL program it runs (proof/README.md).
      {:ex_maude, "~> 0.4.3", only: :proof},
      # Built from the locked source: without REBUILD_ERLEXEC, erlexec 2.6 downloads its
      # port program from the newest GitHub release, unpinned and unverified. USE_EPOLL=0
      # keeps poll(2), as 2.5 had: with 2.6's epoll loop a shell can outlive its killed
      # terminal (prop/hal_c2/terminal_prop_test.exs finds it).
      {:erlexec, "~> 2.6", system_env: [{"REBUILD_ERLEXEC", "1"}, {"USE_EPOLL", "0"}]},
      # Upstream master with akash-akya/exile#63: startup waits on the helper's port, not
      # on an accept that can fail with {:invalid, :select_sent} (erlang/otp#12421) or a
      # slow helper's :timeout (hal-c2/hal-c2#1682). Back to {:exile, "~> 0.15"} (or the
      # release that carries #63) from hex once one does.
      {:exile,
       git: "https://github.com/akash-akya/exile.git",
       ref: "d7b5d0340c39b83d88fe0a7c362d083a158bc72d"},
      {:exqlite, "~> 0.41"},
      # The OpenShell gateway's gRPC API (HalC2.OpenShell.Client), over Mint with mTLS.
      {:grpc, "~> 1.0"},
      # Web Push delivery (HalC2.Push.WebPush), connecting to the address it vetted.
      {:mint, "~> 1.12"},
      {:mint_web_socket, "~> 1.0"},
      # The security ratchet in CI (`mix deps.audit`, `mix sobelow.check`), never
      # compiled into a release.
      {:mix_audit, "~> 2.1", only: [:dev, :test], runtime: false},
      # GPL-3.0, for the property tests in prop/ only: never compiled into the MC.
      {:propcheck, "~> 1.5", only: :prop},
      # The messages generated from OpenShell's proto/ (lib/hal_c2/open_shell/proto).
      {:protobuf, "~> 0.17"},
      # The Slack connection plugins borrow (HalC2.Slack): the Web API.
      {:slack_elixir, "~> 1.2"},
      {:sobelow, "~> 0.18.1", only: [:dev, :test], runtime: false},
      # The streams' memory-release receipt (`HalC2.Streams.Server`); already
      # carried by Bandit and Plug, named here because the MC emits on it itself.
      {:telemetry, "~> 1.0"},
      {:tz, "~> 0.28"},
      {:websock_adapter, "~> 0.6"},
      # Slack's Socket Mode (HalC2.Slack.Socket).
      {:websockex, "~> 0.5.1"},
      {:x509, "~> 0.9"}
    ]
  end

  # The Cursor sidecar (packages/cursor-acp) ships in the release's priv/, bundled to
  # plain JavaScript so any Node 22+ runs it. Its SDK is
  # installed flat by npm (no symlinks, this platform's native package only), so the
  # tree survives copying into an app bundle and code signing. Workspace packages the
  # sidecar imports (bundled in by esbuild) therefore stay in its devDependencies:
  # `dependencies` below is copied verbatim for npm, which knows no `workspace:`.
  # The install is locked: the committed manifest and lockfile in
  # packages/cursor-acp/release-lock (see its README) are what `npm ci` installs, so a
  # release never resolves the SDK's transitive dependencies at build time. No
  # package in the locked tree has an install script (the platform packages are
  # prebuilt binaries picked by os/cpu), so `--ignore-scripts` loses nothing.
  defp stage_cursor_acp(release) do
    root = Path.expand("../..", __DIR__)
    package = Path.join(root, "packages/cursor-acp")
    lock = Path.join(package, "release-lock")
    target = Path.join([release.path, "lib", "hal_c2-#{release.version}", "priv", "cursor-acp"])
    File.rm_rf!(target)
    File.mkdir_p!(target)

    %{"dependencies" => deps} =
      package |> Path.join("package.json") |> File.read!() |> JSON.decode!()

    %{"dependencies" => locked_deps} =
      lock |> Path.join("package.json") |> File.read!() |> JSON.decode!()

    if deps != locked_deps do
      Mix.raise("""
      packages/cursor-acp/release-lock/package.json does not match the dependencies of
      packages/cursor-acp/package.json. Update it, regenerate its lockfile
      (npm install --package-lock-only --ignore-scripts in that directory),
      review the diff, and commit both. See packages/cursor-acp/release-lock/README.md.
      """)
    end

    File.cp!(Path.join(lock, "package.json"), Path.join(target, "package.json"))
    File.cp!(Path.join(lock, "package-lock.json"), Path.join(target, "package-lock.json"))

    run!(
      "npm",
      ~w(ci --omit=dev --ignore-scripts --no-audit --no-fund --no-bin-links),
      target
    )

    verify_cursor_acp_lock!(target)

    run!(
      Path.join(package, "node_modules/.bin/esbuild"),
      ~w(src/main.ts --bundle --platform=node --format=esm --external:@cursor/sdk) ++
        ["--outfile=#{target}/main.mjs"],
      package
    )

    release
  end

  # `npm ci` already refuses a lockfile out of sync with the manifest; this fails
  # the release when the staged tree is not the locked one: every locked package
  # present at its locked version (platform packages of other platforms are in
  # the lock but not installed, so only installed ones are held to it), and no
  # top-level package the lock does not name.
  defp verify_cursor_acp_lock!(target) do
    %{"packages" => packages} =
      target |> Path.join("package-lock.json") |> File.read!() |> JSON.decode!()

    for {path, %{"version" => version}} <- packages, path != "" do
      installed = Path.join([target, path, "package.json"])

      if File.exists?(installed) do
        %{"version" => found} = installed |> File.read!() |> JSON.decode!()

        if found != version do
          Mix.raise(
            "staged cursor-acp: #{path} is #{found}, the lockfile pins #{version}; " <>
              "the staged tree does not match packages/cursor-acp/release-lock/package-lock.json"
          )
        end
      end
    end

    locked =
      for {path, _} <- packages,
          String.starts_with?(path, "node_modules/"),
          into: MapSet.new(),
          do: path |> String.trim_leading("node_modules/") |> top_level_package()

    staged =
      target
      |> Path.join("node_modules")
      |> File.ls!()
      |> Enum.reject(&String.starts_with?(&1, "."))
      |> Enum.flat_map(fn
        "@" <> _ = scope ->
          [target, "node_modules", scope]
          |> Path.join()
          |> File.ls!()
          |> Enum.map(&"#{scope}/#{&1}")

        name ->
          [name]
      end)
      |> MapSet.new()

    extra = MapSet.difference(staged, locked)

    unless MapSet.size(extra) == 0 do
      Mix.raise(
        "staged cursor-acp holds packages the lockfile does not name: " <>
          (extra |> Enum.sort() |> Enum.join(", "))
      )
    end
  end

  # The top-level package a lockfile path under node_modules/ belongs to: a
  # scoped name is two segments, any other is one.
  defp top_level_package(path) do
    case String.split(path, "/") do
      ["@" <> _ = scope, name | _] -> "#{scope}/#{name}"
      [name | _] -> name
    end
  end

  # The machine-files helper (native/machine-files, HalC2.MachineFiles.Helper), the
  # orphan reaper's (native/pid-kill, HalC2.Subprocess.Orphans), the agent microVM
  # launcher and the Mermaid renderer in priv/bin. The first three are Linux-only.
  defp stage_native_helpers(release) do
    crates =
      if :os.type() == {:unix, :linux},
        do: ~w(machine-files pid-kill agent-microvm mermaid),
        else: ~w(mermaid)

    root = Path.expand("../..", __DIR__)
    target = Path.join([release.path, "lib", "hal_c2-#{release.version}", "priv", "bin"])
    File.mkdir_p!(target)

    for crate <- crates do
      manifest = Path.join(root, "native/#{crate}/Cargo.toml")

      run!("cargo", ["build", "--locked", "--release", "--manifest-path", manifest], root,
        env: cargo_env()
      )

      built = Path.join(root, "native/#{crate}/target/release/hal-c2-#{crate}")
      File.cp!(built, Path.join(target, "hal-c2-#{crate}"))
      File.chmod!(Path.join(target, "hal-c2-#{crate}"), 0o755)
    end

    release
  end

  # The bundled plugin packages (`priv/bundled-plugins.txt`, read by
  # `HalC2.Plugins.Bundled`) ship in the release's priv/bundled-plugins/<id>,
  # copied from the repository's plugins/<id> without any `.git` checkout.
  defp stage_bundled_plugins(release) do
    root = Path.expand("../..", __DIR__)

    ids =
      Path.expand("priv/bundled-plugins.txt", __DIR__)
      |> File.read!()
      |> String.split(["\n", "\r"], trim: true)
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == "" or String.starts_with?(&1, "#")))

    target =
      Path.join([release.path, "lib", "hal_c2-#{release.version}", "priv", "bundled-plugins"])

    File.rm_rf!(target)
    File.mkdir_p!(target)

    for id <- ids do
      File.cp_r!(Path.join(root, "plugins/#{id}"), Path.join(target, id))
      File.rm_rf!(Path.join([target, id, ".git"]))
    end

    release
  end

  # The bundled app template packages (`priv/bundled-templates.txt`, read by
  # `HalC2.Templates.Bundled`) ship in the release's priv/bundled-templates/<id>,
  # copied from the repository's templates/<id> without any `.git` directory.
  defp stage_bundled_templates(release) do
    root = Path.expand("../..", __DIR__)

    ids =
      Path.expand("priv/bundled-templates.txt", __DIR__)
      |> File.read!()
      |> String.split(["\n", "\r"], trim: true)
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == "" or String.starts_with?(&1, "#")))

    target =
      Path.join([release.path, "lib", "hal_c2-#{release.version}", "priv", "bundled-templates"])

    File.rm_rf!(target)
    File.mkdir_p!(target)

    for id <- ids do
      File.cp_r!(Path.join(root, "templates/#{id}"), Path.join(target, id))
      File.rm_rf!(Path.join([target, id, ".git"]))
    end

    release
  end

  # Cargo runs rustc in each dependency's source directory. Where rustc is a mise shim, a
  # crate that ships its own mise.toml (mmdflux does) fails the build as untrusted config,
  # so mise skips the config files under cargo's sources.
  defp cargo_env do
    cargo_home = System.get_env("CARGO_HOME") || Path.expand("~/.cargo")

    ignored = [
      System.get_env("MISE_IGNORED_CONFIG_PATHS"),
      Path.join(cargo_home, "registry"),
      Path.join(cargo_home, "git")
    ]

    [{"MISE_IGNORED_CONFIG_PATHS", ignored |> Enum.reject(&(&1 in [nil, ""])) |> Enum.join(":")}]
  end

  # `mix features [--backlog] [glob ...] [-- mix test args]` runs the repo's `@mc`
  # Gherkin scenarios (`features/`) and nothing else. Globs are relative to `features/`
  # and default to every file; `--backlog` (or INCLUDE_BACKLOG=1) also runs the
  # `@backlog` and `@backlog-mc` ones. See test/support/features.ex. One scenario:
  # `mix features <file> --backlog -- --max-cases 1 --only "test:test <scenario name>"`;
  # inside a `Rule:` the name carries the rule's: `test:test <Rule>: <scenario name>`. A
  # filter that matches nothing fails the run (ExUnit's "no test was executed"), and test
  # flags before the `--` are refused: left to the globs they would run the whole file,
  # which under load is what crashed the MC. A user's `--only` (also `--only=...`) replaces the `--only cucumber` the alias adds,
  # since ExUnit ORs them, so it sets the whole scope: use a scenario's `test:` name, not a
  # tag plain tests in `test/` may carry too.
  defp features(args) do
    {ours, rest} = Enum.split_while(args, &(&1 != "--"))
    {flags, globs} = Enum.split_with(ours, &(&1 == "--backlog"))
    stray = Enum.filter(globs, &String.starts_with?(&1, "-"))

    if stray != [],
      do:
        Mix.raise(
          "mix features: #{Enum.join(stray, " ")} belongs after a `--`, or the whole file runs. " <>
            ~s|Try: mix features <file> -- --max-cases 1 --only "test:test <Rule>: <scenario name>"|
        )

    if globs != [], do: System.put_env("HAL_C2_FEATURES", Enum.join(globs, ","))
    System.put_env("HAL_C2_FEATURES", System.get_env("HAL_C2_FEATURES") || "**/*.feature")

    if flags != [] or System.get_env("INCLUDE_BACKLOG") in ["1", "true"],
      do: System.put_env("HAL_C2_FEATURES_BACKLOG", "1")

    Mix.env(:test)
    test_args = Enum.drop(rest, 1)
    user_only? = Enum.any?(test_args, &(&1 == "--only" or String.starts_with?(&1, "--only=")))
    only = if user_only?, do: [], else: ["--only", "cucumber"]
    Mix.Task.run("test", only ++ test_args)
  end

  # `mix prop [mix test args]` runs the stateful property tests in prop/. They are
  # GPL-3.0 because PropCheck is, so they stay out of `mix test` and every release.
  defp prop(args) do
    # A MIX_ENV naming another environment loaded the project there, so `test/`
    # would run with PropCheck's environment instead of `prop/`.
    if System.get_env("MIX_ENV") not in [nil, "prop"],
      do: Mix.raise("mix prop runs in the prop environment; unset MIX_ENV or set it to prop")

    Mix.env(:prop)
    # `mix test` refuses an environment other than :test unless MIX_ENV names it.
    System.put_env("MIX_ENV", "prop")
    Mix.Task.run("test", args)
  end

  # `mix proof [mix test args]` model checks the Maude models in proof/ against the
  # MC's code: every interleaving up to a bound, where a property only samples some.
  defp proof(args) do
    if System.get_env("MIX_ENV") not in [nil, "proof"],
      do: Mix.raise("mix proof runs in the proof environment; unset MIX_ENV or set it to proof")

    Mix.env(:proof)
    System.put_env("MIX_ENV", "proof")

    # Maude itself, unless MAUDE_PATH names one: where config/proof.exs looks for it.
    unless System.get_env("MAUDE_PATH") || File.exists?("_build/maude/maude") do
      Mix.Task.run("deps.loadpaths")
      # The installer fetches over HTTPS, and a mix task has only Mix's own applications loaded.
      Enum.each([:inets, :ssl, :public_key], &Mix.ensure_application!/1)
      Mix.Task.run("maude.install", ["--path", "_build/maude"])
    end

    Mix.Task.run("test", args)
  end

  # The OpenShell reaper's unit (`HalC2.OpenShell.Service`) runs `mix hal_c2.openshell reap`
  # every minute, whatever state this checkout is in. It runs what was last compiled: to
  # find and run the task Mix would check the deps and compile, which fails while either is
  # out of date and prints every stored warning again. `app.config --no-compile` will not
  # do: under another Elixir than the build's it deletes the build.
  defp openshell(["reap" | _] = args) do
    Mix.Project.build_path() |> Path.join("lib/*/ebin") |> Path.wildcard() |> Code.prepend_paths()

    unless Code.ensure_loaded?(HalC2.OpenShell.Command),
      do: Mix.raise("Nothing is compiled in #{Mix.Project.build_path()}; run `mix compile`")

    Path.expand("config/runtime.exs", __DIR__)
    |> Config.Reader.read!(env: Mix.env(), target: Mix.target())
    |> Application.put_all_env(persistent: true)

    apply(HalC2.OpenShell.Command, :main, [args])
  end

  defp openshell(args), do: Mix.Task.run("hal_c2.openshell", args)

  # `HAL_C2_MC_VERSION` names a build apart from the release in `VERSION` (nightlies, local builds).
  defp hal_c2_version do
    System.get_env("HAL_C2_MC_VERSION") || release_version()
  end

  defp release_version do
    Path.expand("VERSION", __DIR__) |> File.read!() |> String.trim()
  end

  # What a running MC compares with a new release to decide whether a release
  # upgrade can take it there in place (`HalC2.Upgrade`): which applications are
  # HAL-C2's own code, and what that code runs on, each part of which only a restart
  # can change.
  defp write_upgrade_manifest(release) do
    rel = Path.join([release.path, "releases", release.version])
    own = Path.join([release.path, "lib", "hal_c2-#{release.version}"])
    root = Path.expand("../..", __DIR__)

    digest = fn paths ->
      paths
      |> Enum.sort()
      # sys.config names its own release directory, which changes with every version.
      |> Enum.map(
        &{Path.relative_to(&1, release.path)
         |> Path.relative_to(root)
         |> String.replace(release.version, "{version}"),
         &1 |> File.read!() |> String.replace(release.version, "{version}")}
      )
      |> :erlang.term_to_binary()
      |> then(&Base.encode16(:crypto.hash(:sha256, &1), case: :lower))
    end

    # From the release itself: `lib/` can hold other versions' directories.
    versions = fn apps ->
      for {name, properties} <- apps,
          into: %{},
          do: {to_string(name), to_string(properties[:vsn])}
    end

    manifest = %{
      "version" => release.version,
      "otpRelease" => to_string(:erlang.system_info(:otp_release)),
      "erts" => release.erts_version |> to_string(),
      "platform" => platform(),
      "applications" => versions.(release.applications),
      "code" => ["hal_c2"],
      # Erlang's own applications come with the runtime, whose patch releases the
      # code does not depend on.
      "dependencies" =>
        versions.(
          for {name, properties} = app <- release.applications,
              name != :hal_c2 and not properties[:otp_app?],
              do: app
        ),
      # Packages built for the build machine's platform, which no other can use: by
      # their sources, so a bundle from another platform with the same ones is as good.
      "packages" =>
        digest.(
          [
            Path.join(own, "priv/cursor-acp/package.json"),
            Path.join(own, "priv/cursor-acp/package-lock.json")
          ] ++
            for(
              crate <- ~w(machine-files pid-kill agent-microvm),
              file <-
                Enum.map(~w(Cargo.toml Cargo.lock), &Path.join(root, "native/#{crate}/#{&1}")) ++
                  Path.wildcard(Path.join(root, "native/#{crate}/src/*.rs")),
              do: file
            )
        ),
      "config" =>
        digest.(
          for f <- ~w(sys.config runtime.exs vm.args),
              File.exists?(Path.join(rel, f)),
              do: Path.join(rel, f)
        ),
      # The emulator's flags, which only a restart changes.
      "vmArgs" => digest.(Enum.filter([Path.join(rel, "vm.args")], &File.exists?/1)),
      # The newest store this version opens, which the MC it replaces checks its own
      # against before anything moves (`HalC2.Upgrade.Preflight.store/2`).
      "storeSchema" => HalC2.Store.schema_version(),
      # The release carries SASL, so `release_handler` can install the next one in place.
      "releaseUpgrades" => true
    }

    File.write!(Path.join(rel, "upgrade.json"), JSON.encode!(manifest))
    release
  end

  defp platform do
    os = :os.type() |> elem(1) |> to_string()
    arch = :erlang.system_info(:system_architecture) |> to_string()

    arch =
      cond do
        arch =~ ~r/aarch64|arm64/ -> "arm64"
        arch =~ ~r/x86_64|amd64/ -> "x64"
        true -> arch
      end

    "#{os}-#{arch}"
  end

  defp run!(command, args, cd, opts \\ []) do
    {_, 0} =
      System.cmd(command, args, [cd: cd, into: IO.stream(), stderr_to_stdout: true] ++ opts)
  end
end

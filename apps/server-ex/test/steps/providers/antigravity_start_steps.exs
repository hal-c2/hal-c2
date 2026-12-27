defmodule HalC2.Steps.Providers.AntigravityStart do
  @moduledoc """
  The steps of `features/providers/antigravity.feature` about starting, checking and
  installing Antigravity, on the environment and the helpers of
  `HalC2.Steps.Providers.Antigravity`: Google's runtime and the `agy` CLI are the scripted
  fake, a failing download is this machine's own listener, and nothing leaves it.
  """
  use Cucumber.StepDefinition

  import ExUnit.Assertions
  import HalC2.Test.Shell, only: [sh: 1]

  alias HalC2.Acp.Antigravity
  alias HalC2.Acp.Antigravity.SessionFiles
  alias HalC2.Steps.Providers.Antigravity, as: Steps
  alias HalC2.Test.{FakeAcp, Mc}
  alias HalC2.Test.Mc.World

  @instance "antigravity"

  # What Google's runtime says as it dies on a machine without `::1`, with the link it
  # had already printed.
  @no_ipv6 """
  Open https://accounts.google.com/o/oauth2/v2/auth?client_id=agy&state=s3cret to sign in
  F0000 net_util.cc:88] Check failed: enforce_kernel_ipv6_support: no AF_INET6 loopback
  """
  @ipv6_needed "Antigravity needs IPv6 loopback to start"

  # --- who is asking -------------------------------------------------------------------

  # A managed runtime's version is its install record's; one of the user's own, which
  # does not know its version, has none.
  step ~r/^the Antigravity runtime is version (?<version>\S+)$/,
       %{args: [version]} = context do
    FakeAcp.configure(context, &Map.put(&1, "version", version))

    if version == "unknown",
      do: custom(context),
      else: tap(context, &Steps.place(&1, "agy_acp_server_" <> version))
  end

  step "an Antigravity session starts", context do
    context = context |> Steps.signed_in() |> FakeAcp.thread("Work")
    FakeAcp.send_message(context, "hello")
    FakeAcp.await_run(context, "completed")
    context
  end

  step ~r/^the session names its client (?<client>.+)$/, %{args: [client]} = context do
    expected =
      case client do
        "HAL-C2, with HAL-C2's version" -> {"hal-c2", "HAL-C2", HalC2.Upgrade.version()}
        "\"zed\"" -> {"zed", nil, "0.0.0"}
      end

    assert [_ | _] = calls = FakeAcp.received(context, "initialize")

    for %{"params" => %{"clientInfo" => info}} <- calls,
        do: assert({info["name"], info["title"], info["version"]} == expected)

    context
  end

  # --- the version ---------------------------------------------------------------------

  step "Antigravity runs from a custom executable", context do
    custom(context)
  end

  step "it reported version {string} when its session started", %{args: [version]} = context do
    FakeAcp.configure(context, &Map.put(&1, "version", version))
    context = Steps.running_session(context)
    assert %{"version" => ^version} = FakeAcp.entry(@instance)
    context
  end

  step "a later version check of that executable cannot tell its version", context do
    FakeAcp.configure(context, &Map.put(&1, "version", "unknown"))
    seen = length(FakeAcp.received(context, "initialize"))
    FakeAcp.probe(@instance)
    # A second session's start is such a check too.
    context = context |> FakeAcp.thread("Later") |> FakeAcp.send_message("hello")
    FakeAcp.await_run(context, "completed")
    assert length(FakeAcp.received(context, "initialize")) > seen
    context
  end

  step "Antigravity is still shown as version {string}", %{args: [version]} = context do
    assert %{"version" => ^version} = FakeAcp.entry(@instance)
    # Nor does the MC forget it with what else it read from the agent.
    assert %{"version" => ^version} = FakeAcp.probe(@instance)
    {providers, context} = FakeAcp.open_config(context)
    assert %{"version" => ^version} = FakeAcp.find(providers, @instance)
    context
  end

  # --- a missing runtime ---------------------------------------------------------------

  step ~s(the Antigravity app and its "agy" CLI are installed on the host), context do
    cli(on_path(context, "agy"), context)
    context
  end

  step "this environment has no Antigravity ACP runtime", context do
    removed()
    HalC2.Acp.forget(@instance)
    context
  end

  step "Antigravity's message says its ACP runtime is missing on this environment", context do
    entry = FakeAcp.find(context.providers, @instance)
    assert entry["installed"] == false
    assert entry["message"] =~ "Antigravity's ACP runtime is missing in this environment."
    Map.put(context, :message, entry["message"])
  end

  step "points to this environment's provider settings to install it", context do
    assert context.message =~ "Install it from this environment's provider settings."
    context
  end

  step "says the Antigravity app, IDE and CLI are separate installations", context do
    assert context.message =~ "The Antigravity app, IDE and CLI are separate installations."
    context
  end

  # --- a sign-in without its link ------------------------------------------------------

  # The scenario's sign-in has its link by now, as the one that expires on the user has:
  # it gives way to one Google was never reached for.
  step "30 seconds pass without Antigravity offering a Google link", context do
    World.put_app_env(:provider_auth_hint_ms, %{unreached: 0})
    context |> unlinked() |> await_said("Antigravity has not reached Google")
  end

  step "the Account row says Antigravity has not reached Google yet", context do
    assert %{"phase" => "starting", "message" => message} = context.auth
    assert message =~ "Antigravity has not reached Google after 30 seconds."
    context
  end

  step "it names broken IPv6 as a common cause", context do
    assert context.auth["message"] =~ "Broken IPv6 is a common cause."
    context
  end

  # The hint is due as soon as it may be, so one counted from the click shows at once.
  step "Antigravity takes 60 seconds to start on the MC's machine", context do
    World.put_app_env(:provider_auth_hint_ms, %{unreached: 0})

    FakeAcp.configure(context, fn config ->
      Map.merge(config, %{
        "waitForFileOn" => %{"initialize" => "started"},
        "hangMethods" => ["authenticate"]
      })
    end)

    context
  end

  step "the user starts Google sign-in", context do
    Steps.start_flow(context)
  end

  step "the Account row does not say Antigravity has not reached Google while it starts",
       context do
    await_received(context, "initialize")

    assert %{"phase" => "starting", "message" => "Starting " <> _} = Steps.current_auth(context)

    context
  end

  step "it says so only once 30 seconds pass after the start without a Google link", context do
    context =
      context
      |> Steps.release_file("started")
      |> await_said("Antigravity has not reached Google after 30 seconds.")

    await_received(context, "authenticate")
    context
  end

  step "five minutes pass without Antigravity offering a Google link", context do
    context |> unlinked() |> expire()
  end

  step "the user is told Antigravity could not reach Google, not that sign-in expired",
       context do
    assert context.auth["message"] ==
             "Antigravity could not reach Google. Check this machine's network connection, then start sign-in again."

    context
  end

  step "the Antigravity runtime hangs during startup", context do
    FakeAcp.configure(context, &Map.put(&1, "hangMethods", ["initialize"]))
    context
  end

  step "the user starts Antigravity sign-in", context do
    context = Steps.start_flow(context)
    await_received(context, "initialize")
    expire(context)
  end

  step "the failure reports that the Antigravity runtime did not respond rather than a network error",
       context do
    assert context.auth["message"] ==
             "Antigravity did not respond. Its runtime may not run on this machine."

    [%{"pid" => pid} | _] = FakeAcp.starts(context)
    assert {_, 1} = System.cmd("kill", ["-0", "#{pid}"], stderr_to_stdout: true)
    context
  end

  # --- text generation -----------------------------------------------------------------

  step "Antigravity is picked for text generation", context do
    context
    |> World.create_project("shop")
    |> World.update_settings(%{
      "textGenerationModelSelection" => %{
        "instanceId" => @instance,
        "model" => "antigravity-default"
      }
    })
    # The message itself is asked for, not a commit.
    |> Map.put(:text_log, [])
  end

  step "a Google sign-in is still running", context do
    Steps.start_sign_in(context)
  end

  step "the Antigravity settings are incomplete", context do
    Steps.write_settings(
      context,
      &put_in(&1, ["providers", @instance, "authMethod"], "gemini-api-key")
    )
  end

  step "the user is signed out of Antigravity", context do
    refute File.exists?(Antigravity.token_path(@instance))
    assert Antigravity.account(@instance) == nil
    context
  end

  step "the failure says which setting is missing", context do
    assert {:error, "Enter a Gemini API key in the Antigravity provider settings.", _} =
             context.reply

    context
  end

  step "the failure says to sign in to Antigravity", context do
    assert {:error, "Sign in to Antigravity in Settings before you continue.", _} = context.reply
    context
  end

  # --- what a killed MC left -----------------------------------------------------------

  step "a killed MC left large extracted Antigravity runtimes behind", context do
    # One a session made stands in for each: the killed MC's names are its own.
    {:ok, made} = SessionFiles.runtime_dir(Antigravity.profile(@instance))
    SessionFiles.release(made)

    left =
      for n <- 1..2 do
        dir = Path.join(Path.dirname(made), "run-#{n}")
        File.mkdir_p!(dir)
        File.write!(Path.join(dir, "agy_acp_server.bin"), String.duplicate("x", 4096))
        dir
      end

    test = self()

    World.put_app_env(:antigravity_remove, fn dir ->
      send(test, {:removing, dir, self()})

      receive do
        :go -> File.rm_rf(dir)
      end
    end)

    Map.put(context, :leftovers, left)
  end

  # The application's own child, whose start the ones after it wait for.
  step "the MC is ready without waiting for those files to be deleted", context do
    children = Enum.map(HalC2.Application.children(), &Supervisor.child_spec(&1, []))
    at = Enum.find_index(children, &(&1.id == :antigravity_leftovers))
    assert at != nil and at < Enum.find_index(children, &(&1.id == :continue))
    {:ok, _} = Supervisor.start_link([Enum.at(children, at)], strategy: :one_for_one)
    assert_receive {:removing, dir, remover}, 5_000
    assert dir in context.leftovers
    for dir <- context.leftovers, do: assert(File.exists?(dir))
    Map.put(context, :remover, {remover, dir})
  end

  step "they are deleted in the background before any Antigravity session starts", context do
    {remover, first} = context.remover
    ended = Process.monitor(remover)
    send(remover, :go)
    [second] = context.leftovers -- [first]
    assert_receive {:removing, ^second, ^remover}, 5_000
    send(remover, :go)
    assert_receive {:DOWN, ^ended, _, _, :normal}, 5_000
    for dir <- context.leftovers, do: refute(File.exists?(dir))
    assert FakeAcp.starts(context) == []
    context
  end

  # --- what keeps it from starting -----------------------------------------------------

  step "the MC's machine has no IPv6 loopback", context do
    FakeAcp.configure(
      context,
      &Map.merge(&1, %{"die" => ["initialize"], "dieStderr" => @no_ipv6})
    )

    context
  end

  step "the user installs the Antigravity runtime or starts a session", context do
    {%{"phase" => "failed", "message" => install}, context} = install(context)
    context = context |> Steps.signed_in() |> FakeAcp.thread("Work")
    FakeAcp.send_message(context, "hello")
    state = FakeAcp.await_run(context, "failed")
    Map.merge(context, %{told: [install, Steps.last_error(state)], failed_state: state})
  end

  step "the user is told Antigravity needs IPv6 loopback to start", context do
    assert [install, session] = context.told
    assert install =~ @ipv6_needed
    assert session =~ @ipv6_needed
    context
  end

  step "no Google sign-in address is shown in the error", context do
    for said <- context.told, do: refute(said =~ ~r/google\.com|s3cret/)
    refute inspect(context.failed_state, limit: :infinity) =~ "s3cret"
    context
  end

  step "a failed check of a new runtime keeps the previous one", context do
    Steps.previous_unchanged(context)
  end

  step "Antigravity's runtime cannot reach its models without a SOCKS proxy dependency",
       context do
    context = Steps.signed_in(context)

    FakeAcp.configure(
      context,
      &Map.put(&1, "sessionError", %{
        "code" => -32603,
        "message" => "Internal error",
        "data" => %{"details" => "python-socks is required to use a SOCKS proxy"}
      })
    )

    Map.put(context, :listed, FakeAcp.entry(@instance)["models"])
  end

  step "the error explains that the runtime is missing its SOCKS proxy dependency", context do
    assert {:error, message, _} = context.reply
    assert message =~ "Antigravity's runtime is missing its SOCKS proxy dependency (python-socks)"
    context
  end

  step "the models listed before the refresh are kept", context do
    assert [%{"slug" => "fake/one"}] = context.listed
    {providers, context} = FakeAcp.open_config(context)
    entry = FakeAcp.find(providers, @instance)
    assert entry["models"] == context.listed
    assert entry["auth"]["status"] == "authenticated"
    context
  end

  # --- installing ----------------------------------------------------------------------

  step "the user installs Antigravity from provider settings", context do
    # Another client watches the providers without having asked for anything.
    context
    |> Steps.signed_in()
    |> rename_model("Checked")
    |> World.put_client("phone", Mc.connect(context.mc))
    |> watch_providers("phone")
    |> watch_providers("default")
    |> Steps.downloading()
  end

  step "the installation finishes", context do
    send(context.fetch_worker, :go)
    assert {%{"phase" => "succeeded"}, context} = settled(context)
    context
  end

  step "the MC checks Google account access once and every client sees the result", context do
    # A model nobody had read before the check.
    context =
      context |> await_model("phone", "Checked") |> await_model("default", "Checked")

    assert checks(context) == 1
    context
  end

  step "the check still runs when the client that started the installation has disconnected",
       context do
    removed()
    context = context |> rename_model("Two") |> Steps.downloading()
    Mint.HTTP.close(World.client(context).conn)
    send(context.fetch_worker, :go)
    context = await_model(context, "phone", "Two")
    assert checks(context) == 2
    context |> World.put_client(Mc.connect(context.mc)) |> Map.delete(:install_sub)
  end

  # Each is over before the install that is checked, whose one check is then the only one.
  step "a failed or cancelled installation, or a disabled instance, is not checked", context do
    removed()
    Steps.fetch(context, :corrupt)
    assert {%{"phase" => "failed"}, context} = install(context)

    context = Steps.downloading(context)

    {%{"phase" => "cancelled"}, context} =
      World.call!(context, "provider.install.cancel", %{
        "instanceId" => @instance,
        "operationId" => context.install_state["operationId"]
      })

    Steps.fetch(context, :copy)
    context = FakeAcp.enable(context, @instance, false)
    assert {%{"phase" => "succeeded"}, context} = install(context)
    context = FakeAcp.enable(context, @instance, true)

    context = rename_model(context, "Three")
    assert {%{"phase" => "succeeded"}, context} = install(context)
    context = await_model(context, "phone", "Three")
    assert checks(context) == 3
    context
  end

  step ~r/^installing Antigravity encounters (?<cause>.+)$/, %{args: [cause]} = context do
    case cause do
      "a network or HTTP download failure" ->
        # The MC's own download, from this machine: a server that refuses it, then none.
        Application.delete_env(:hal_c2, :antigravity_fetch)
        Map.put(context, :sources, [refusing(), "http://127.0.0.1:1/runtime.zip"])

      "a Linux kernel using 16 KiB pages" ->
        World.put_app_env(:antigravity_platform, {"linux", "arm64"})
        World.put_app_env(:antigravity_page_size, fn -> 16_384 end)
        World.put_app_env(:antigravity_fetch, fn _, _, _ -> flunk("nothing is downloaded") end)
        Map.put(context, :sources, [context.release.url])
    end
  end

  step "the user installs Antigravity", context do
    {told, context} =
      Enum.map_reduce(context.sources, context, fn url, context ->
        World.put_app_env(:antigravity_release, %{context.release | url: url})
        assert {%{"phase" => "failed", "message" => message}, context} = install(context)
        {message, context}
      end)

    Map.put(context, :told, told)
  end

  step ~r/^the error clearly names (?<explanation>.+)$/, %{args: [explanation]} = context do
    case explanation do
      "the download or network failure" ->
        assert context.told == [
                 "The Antigravity download failed (HTTP 503).",
                 "The Antigravity download failed. Check the connection and try again."
               ]

        Steps.previous_unchanged(context)

      "that 16 KiB-page Linux kernels are not supported" ->
        assert [message] = context.told
        assert message =~ "needs a Linux kernel with 4 KiB memory pages."
        assert message =~ "16 KiB-page Linux kernels"
        assert message =~ "are not supported."
        context
    end
  end

  # --- the CLI, and where an executable is ---------------------------------------------

  step ~r/^the user sets Antigravity's binary path to (?<path>.+)$/, %{args: [path]} = context do
    case path do
      ~s("agy") ->
        cli(on_path(context, "agy"), context)

      ~s("agy" on Windows, installed as "agy.exe") ->
        World.put_app_env(:os_type, {:win32, :nt})
        World.put_app_env(:antigravity_platform, {"win32", "x64"})
        cli(on_path(context, "agy.exe", ";"), context)

      # A link to the version manager, which runs the tool it is called as.
      ~s(a version manager's "agy" shim, such as mise's) ->
        manager = Path.join(Mc.tmp_dir(context.mc, "mise"), "mise")

        cli(
          manager,
          context,
          ~S([ "${0##*/}" = agy ] || { echo "mise: no such command" >&2; exit 1; })
        )

        File.ln_s!(manager, on_path(context, "agy"))
    end

    binary_path(context, "agy")
  end

  step ~s(Antigravity's binary path is the "agy" CLI), context do
    cli(on_path(context, "agy"), context)

    # The modes the CLI has, unlike those of the runtime HAL-C2 installs.
    FakeAcp.configure(context, fn config ->
      Map.merge(config, %{
        "rejectUnknownModes" => true,
        "modes" => %{
          "currentModeId" => "default",
          "availableModes" => [
            %{"id" => "default", "name" => "Default"},
            %{"id" => "plan", "name" => "Plan"}
          ]
        }
      })
    end)

    binary_path(context, "agy")
  end

  step ~r/^Antigravity's binary path is set to "(?<path>~[^"]+)"$/,
       %{args: [path]} = context do
    Map.put(context, :tilde, path)
  end

  step "an executable Antigravity runtime sits at that path in the user's home directory",
       context do
    exe = Path.join(Mc.Host.home(context), ".local/bin/agy")
    cli(exe, context)
    context |> Map.put(:exe, exe) |> binary_path(context.tilde)
  end

  step "the MC checks Antigravity's status and starts a session", context do
    HalC2.Acp.forget(@instance)
    context = context |> Steps.signed_in() |> FakeAcp.thread("Work")
    context = Map.put(context, :shown, FakeAcp.probe(@instance))
    FakeAcp.send_message(context, "hello")
    FakeAcp.await_run(context, "completed")
    context
  end

  step "Antigravity is detected as installed and runs from the expanded home path", context do
    assert %{"installed" => true, "status" => "ready"} = context.shown
    assert Enum.uniq(ran(context)) == [context.exe]
    context
  end

  step "the user starts an Antigravity thread", context do
    context = context |> Steps.signed_in() |> FakeAcp.thread("Work")
    FakeAcp.send_message(context, "hello")
  end

  step "the CLI's own ACP server runs the thread without a helper file beside it", context do
    FakeAcp.await_run(context, "completed")
    root = World.project(context).root
    assert [start | _] = Enum.filter(FakeAcp.starts(context), &(&1["cwd"] == root))
    assert ["acp"] = tl(start["argv"])
    refute Map.has_key?(start["env"], "ANTIGRAVITY_HARNESS_PATH")
    assert [exe] = Enum.uniq(ran(context))
    assert Path.rootname(Path.basename(exe)) == "agy"
    assert File.ls!(Path.dirname(exe)) == [Path.basename(exe)]
    context
  end

  step ~r/^the user starts an Antigravity thread in (?<mode>full access|auto-accept edits|supervised)$/,
       %{args: [mode]} = context do
    mode =
      Map.fetch!(
        %{
          "full access" => "full-access",
          "auto-accept edits" => "auto-accept-edits",
          "supervised" => "approval-required"
        },
        mode
      )

    context = context |> Steps.signed_in() |> FakeAcp.thread("Work", mode)
    FakeAcp.send_message(context, "hello")
  end

  # The real wait, longer than the five seconds that failed a session.
  step "the machine is busy and Antigravity's browser check takes ten seconds to start",
       context do
    FakeAcp.configure(context, &Map.put(&1, "delaysMs", %{"initialize" => 10_000}))
    context
  end

  step "the thread opens", context do
    state = FakeAcp.await_run(context, "completed")
    assert Steps.last_error(state) == nil
    assert [_] = Antigravity.sessions(@instance)
    context
  end

  step "a shell command runs without asking", context do
    allowed(context, "run a command")
  end

  step "a file edit applies without asking and a shell command asks", context do
    context |> allowed("edit a file") |> asks()
  end

  step "a shell command asks for approval", context do
    asks(context)
  end

  # --- skills --------------------------------------------------------------------------

  # Ten bodies over the 8 MB a scan may read in all, and one over the 1 MB of one file.
  step "the skill descriptions fit the scan budget but their bodies exceed it", context do
    dir = Path.join([World.project(context).root, ".gemini", "skills"])

    skills =
      for {name, bytes} <- [{"huge", 1_200_000} | for(n <- 1..10, do: {"big-#{n}", 900_000})] do
        header = "---\nname: #{name}\ndescription: What #{name} does\n---\n"
        Steps.write_skill(dir, name, header <> String.duplicate("Ship it.\n", div(bytes, 9)))
        {name, "What #{name} does"}
      end

    Map.put(context, :skills, skills)
  end

  step "Antigravity discovers skills", context do
    Steps.open_skills(context)
  end

  step "all their names and descriptions are available", context do
    listed = for skill <- Steps.listed_skills(context), do: {skill["name"], skill["description"]}
    assert Enum.sort(listed) == Enum.sort(context.skills)
    context
  end

  # --- helpers ------------------------------------------------------------------------

  # Antigravity from an executable of the user's own, with its helper beside it.
  defp custom(context) do
    folder = Steps.manual_folder(context, true)
    binary_path(context, Path.join(folder, "agy_acp_server.par"))
  end

  defp binary_path(context, path),
    do: Steps.write_settings(context, &put_in(&1, ["providers", @instance, "binaryPath"], path))

  # The `agy` CLI at `path`, which notes the name it ran under, after the shell `check`.
  defp cli(path, context, check \\ ":") do
    fake = FakeAcp.fake(context, @instance)
    File.mkdir_p!(Path.dirname(path))

    script = """
    printf '%s\\n' "$0" >> #{sh(Path.join(fake.dir, "ran"))}
    exec #{sh(fake.bin)} "$@"
    """

    File.write!(path, ["#!/bin/sh\n", check, "\n", script])

    File.chmod!(path, 0o755)
  end

  defp ran(context) do
    FakeAcp.fake(context, @instance).dir
    |> Path.join("ran")
    |> File.read!()
    |> String.split("\n", trim: true)
  end

  # Where `name` goes to be found first on the PATH, whose folders `separator` parts as
  # the MC reads it; this machine's own programs still find theirs after it.
  defp on_path(context, name, separator \\ "") do
    dir = Mc.tmp_dir(context.mc, "path")
    World.put_os_env("PATH", dir <> separator <> ":" <> System.get_env("PATH"))
    Path.join(dir, name)
  end

  # A sign-in in place of the scenario's, whose runtime never prints Google's link.
  defp unlinked(context) do
    {_, context} =
      World.call!(context, "provider.auth.cancel", %{
        "instanceId" => @instance,
        "flowId" => context.flow.id
      })

    asked = length(FakeAcp.received(context, "authenticate"))
    FakeAcp.configure(context, &Map.put(&1, "hangMethods", ["authenticate"]))
    context = Steps.start_flow(context)
    await_received(context, "authenticate", asked)
    context
  end

  # The flow's five-minute timer firing now.
  defp expire(context) do
    [{server, _}] = Registry.lookup(HalC2.ProviderAuth.Registry, @instance)
    send(server, {:expire, context.auth["flowId"]})
    Steps.await_auth(context, "failed")
  end

  defp await_received(context, method, before \\ 0),
    do: Steps.wait_for(fn -> length(FakeAcp.received(context, method)) > before end)

  # The Account row, once its message starts with `said`.
  defp await_said(context, said) do
    {name, _instance, id} = context.auth_at

    {frame, client} =
      Mc.await(
        World.client(context, name),
        &(&1["t"] == "providerAuth" and &1["id"] == id and
            String.starts_with?(&1["state"]["message"] || "", said)),
        15_000
      )

    context |> World.put_client(name, client) |> Map.put(:auth, frame["state"])
  end

  # An install run to its end, and how it ended.
  defp install(context) do
    context = Steps.installer(context)
    {_, context} = World.call!(context, "provider.install.start", %{"instanceId" => @instance})
    settled(context)
  end

  # How the install under way ends, or ended: a quick one is over before its start is
  # answered, so its state is asked for from then on.
  defp settled(context) do
    id = System.unique_integer([:positive])
    shape = %{"type" => "providerInstall", "mc" => "#{node()}", "instanceId" => @instance}

    {frame, client} =
      World.client(context)
      |> Mc.sub(id, shape)
      |> Mc.await(
        &(&1["t"] == "providerInstall" and &1["id"] == id and
            &1["state"]["phase"] in ~w(succeeded failed)),
        15_000
      )

    {frame["state"], World.put_client(context, client)}
  end

  # The runtime installed before is gone, so installing it downloads it again.
  defp removed, do: File.rm_rf!(Antigravity.managed_dir())

  # How often the account was asked for its models.
  defp checks(context), do: length(FakeAcp.received(context, "session/new"))

  defp rename_model(context, name) do
    options = [
      %{
        "id" => "model",
        "name" => "Model",
        "type" => "select",
        "currentValue" => "fake/one",
        "options" => [%{"value" => "fake/one", "name" => name}]
      }
    ]

    FakeAcp.configure(context, &Map.put(&1, "configOptions", options))
    context
  end

  defp watch_providers(context, name) do
    id = System.unique_integer([:positive])
    client = Mc.sub(World.client(context, name), id, %{"type" => "config", "mc" => "#{node()}"})
    {_, client} = Mc.await(client, &(&1["t"] == "config" and &1["id"] == id))

    context
    |> World.put_client(name, client)
    |> Map.update(:provider_subs, %{name => id}, &Map.put(&1, name, id))
  end

  # Waits until the client `name`, which asks for nothing, was sent Antigravity's `model`.
  defp await_model(context, name, model) do
    id = context.provider_subs[name]

    {_, client} =
      Mc.await(
        World.client(context, name),
        &(&1["t"] == "config.providers" and &1["id"] == id and
            match?([%{"name" => ^model}], FakeAcp.find(&1["providers"], @instance)["models"])),
        15_000
      )

    World.put_client(context, name, client)
  end

  # A server on this machine that answers one request with 503.
  defp refusing do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(listener)

    Task.start_link(fn ->
      {:ok, socket} = :gen_tcp.accept(listener)
      {:ok, _request} = :gen_tcp.recv(socket, 0)

      :ok =
        :gen_tcp.send(
          socket,
          "HTTP/1.1 503 Service Unavailable\r\ncontent-length: 0\r\nconnection: close\r\n\r\n"
        )

      :gen_tcp.close(socket)
    end)

    :ok = :gen_tcp.controlling_process(listener, self())
    "http://127.0.0.1:#{port}/runtime.zip"
  end

  # The agent asked to do it and was told yes, the user having been asked nothing.
  defp allowed(context, text) do
    context = FakeAcp.send_message(context, text)
    state = FakeAcp.await_runs(context, length(Steps.prompts(context)) + 1)
    assert Steps.last_error(state) == nil
    FakeAcp.assert_allowed(context)

    assert HalC2.StreamState.list(state, "runtime-request")
           |> Enum.all?(&(&1["status"] != "pending"))

    context
  end

  defp asks(context) do
    answered = length(FakeAcp.answers(context))
    context = FakeAcp.send_message(context, "run a command")
    assert %{"status" => "pending"} = FakeAcp.await_request(context)
    assert length(FakeAcp.answers(context)) == answered
    context
  end
end

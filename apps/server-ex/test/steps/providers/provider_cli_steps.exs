defmodule HalC2.Steps.Providers.ProviderCli do
  @moduledoc """
  Steps for `features/providers/installed-clis.feature` (`HalC2.ProviderCli`). Each
  installed copy is a shell script under the scenario's temp folder, which appends whose
  it is to `starts.log` unless it was only asked its version, then runs the provider's
  fake. The machine's own PATH folders are not searched (`test_helper.exs`), and the mise
  that is asked is a script answering `which`.
  """
  use Cucumber.StepDefinition

  import ExUnit.Assertions
  import HalC2.Test.Shell, only: [sh: 1]

  alias HalC2.Test.{FakeAcp, Mc}
  alias HalC2.Test.Mc.World

  @instances %{
    "Codex" => "codex",
    "Claude" => "claudeAgent",
    "Grok" => "grok",
    "OpenCode" => "opencode",
    "Pi" => "pi",
    "Muse" => "muse"
  }

  # --- installed copies ----------------------------------------------------------------

  step ~r/^(Homebrew's|the operating system's|mise's) (\w+) CLI is (first|next) on the PATH and works$/,
       %{args: [owner, provider, place]} = context do
    context
    |> machine(provider)
    |> install(owner, works(context, provider))
    |> on_path(owner, place)
  end

  step ~r/^(Homebrew's|the operating system's|mise's) (\w+) CLI is (first|next) on the PATH and fails with "(.*)"$/,
       %{args: [owner, provider, place, said]} = context do
    context |> machine(provider) |> install(owner, fails(said)) |> on_path(owner, place)
  end

  step "mise's {word} CLI is installed and works", %{args: [provider]} = context do
    context |> machine(provider) |> install("mise's", works(context, provider)) |> with_mise()
  end

  step "mise's {word} CLI tells its version but exits with {string} when a session starts",
       %{args: [provider, said]} = context do
    body = ~s([ "$1" = "--version" ] && { echo 9.9.9; exit 0; }\n) <> fails(said)
    context |> machine(provider) |> install("mise's", body) |> with_mise()
  end

  step "Omarchy's Claude dispatcher is first on the PATH", context do
    context = machine(context, "Claude")
    dir = Path.join(context.clis.dir, "omarchy/agent-accounts/bin")

    # As `omarchy-agent-account-exec` finds the CLI: the next one on the PATH.
    script!(Path.join(dir, "claude"), """
    #{log(context, "the dispatcher")}
    IFS=:
    for dir in $PATH; do
      [ "$dir" = #{sh(dir)} ] || [ ! -x "$dir/claude" ] || exec "$dir/claude" "$@"
    done
    exit 127
    """)

    World.put_os_env("PATH", dir <> ":" <> System.get_env("PATH"))
    context
  end

  step "the user set Codex's binary to one that fails with {string}",
       %{args: [said]} = context do
    typed = script!(Path.join(context.clis.dir, "typed/codex"), fails(said))
    set_binary("codex", typed)
    context
  end

  step "Homebrew's Codex CLI is mended and the user refreshes the providers", context do
    context = install(context, "Homebrew's", works(context, "Codex"))
    {_, context} = World.call!(context, "server.refreshProviders", %{})
    context
  end

  # --- what the user does --------------------------------------------------------------

  step ~r/^the user look(?:s|ed) at the providers$/, context do
    look(context)
  end

  step ~r/^the user start(?:s|ed) work with (\w+)$/, %{args: [provider]} = context do
    message(context, provider, "Work on it")
  end

  step "the user starts work with {word} in another thread", %{args: [provider]} = context do
    context |> Map.put(:starts_before, starts(context)) |> message(provider, "Another")
  end

  # --- which copy ran ------------------------------------------------------------------

  step ~r/^(\w+) answers with (Homebrew's|the operating system's|mise's) CLI$/,
       %{args: [_provider, owner]} = context do
    assert List.last(starts(context)) == owner
    assert [_ | _] = World.replies(context, context.current_thread)
    context
  end

  step ~r/^Claude answers with (the operating system's|mise's) CLI, started by the dispatcher$/,
       %{args: [owner]} = context do
    assert Enum.take(starts(context), -2) == ["the dispatcher", owner]
    assert [_ | _] = World.replies(context, context.current_thread)
    context
  end

  step "mise's CLI is not started again", context do
    assert [_ | _] = new = Enum.drop(starts(context), length(context.starts_before))
    refute "mise's" in new
    context
  end

  step "the operating system's CLI was not started", context do
    refute "the operating system's" in starts(context)
    context
  end

  # --- what the provider says -----------------------------------------------------------

  step ~r/^(\w+) is available and says (Homebrew's|the operating system's|mise's) CLI was skipped for "(.*)"$/,
       %{args: [provider, owner, reason]} = context do
    context = look(context)
    entry = entry(context, provider)
    assert entry["status"] == "ready", inspect(entry)
    used = shown(context, "the operating system's")
    assert %{"path" => ^used, "skipped" => skipped} = entry["binary"]
    assert skipped =~ "#{shown(context, owner)}: #{reason}. Using #{used}"
    context
  end

  step "{word} is available and says no CLI was skipped", %{args: [provider]} = context do
    context = look(context)
    entry = entry(context, provider)
    assert entry["status"] == "ready", inspect(entry)
    assert entry["binary"] == %{"path" => shown(context, "mise's")}
    context
  end

  step "Codex says Homebrew's CLI is {string}", %{args: [text]} = context do
    assert entry(context, "Codex")["binary"] == %{
             "path" => shown(context, "mise's"),
             "skipped" => "#{shown(context, "Homebrew's")}: #{text}"
           }

    context
  end

  step "{word} cannot run because Homebrew's CLI is {string} and the operating system's is {string}",
       %{args: [provider, first, second]} = context do
    entry = entry(context, provider)
    assert %{"status" => "error", "installed" => true} = entry
    # Which the contract keeps for a driver this MC does not have. Codex's own check of
    # its CLI says it of any that fails.
    if provider != "Codex", do: refute(entry["availability"] == "unavailable")
    refute entry["binary"]

    assert entry["message"] ==
             "No installed #{context.clis.name} works. #{shown(context, "Homebrew's")}: #{first}; " <>
               "#{shown(context, "the operating system's")}: #{second}."

    context
  end

  step "Codex is unavailable because of {string}", %{args: [reason]} = context do
    entry = entry(context, "Codex")
    assert entry["status"] == "error"
    assert entry["message"] =~ reason
    refute entry["binary"]["skipped"]
    context
  end

  # --- fixtures ------------------------------------------------------------------------

  # The provider's fake and no copy installed yet.
  defp machine(%{clis: _} = context, _provider), do: context

  defp machine(context, provider) do
    context = fake(context, provider)
    dir = Mc.tmp_dir(context.mc, "clis")
    HalC2.ProviderCli.forget()
    Map.put(context, :clis, %{dir: dir, name: name(provider), log: Path.join(dir, "starts.log")})
  end

  defp fake(context, provider) when provider in ["Codex", "Claude"] do
    context = context |> World.fake_providers() |> World.agents()
    World.put_app_env(:codex_command, ["codex", "app-server"])
    World.put_app_env(:claude_command, ["claude"])
    context
  end

  defp fake(context, provider) do
    config = %{"models" => [%{"value" => "fake/one", "name" => "Fake One"}]}

    context =
      case provider do
        "Pi" -> FakeAcp.install_pi(context, %{}, enabled: true)
        "Muse" -> FakeAcp.install_muse(context, %{}, enabled: true)
        _ -> FakeAcp.install(context, @instances[provider], config, enabled: true)
      end

    set_binary(@instances[provider], nil)
    context
  end

  defp set_binary(instance, path) do
    FakeAcp.settings(fn settings ->
      config = get_in(settings, ["providers", instance]) || %{}

      config =
        if path,
          do: Map.put(config, "binaryPath", path),
          else: Map.delete(config, "binaryPath")

      put_in(settings, [Access.key("providers", %{}), instance], config)
    end)
  end

  defp name("Claude"), do: "claude"
  defp name(provider), do: @instances[provider]

  # The fake is made with the first copy, so a body names it only once it is there.
  defp works(_context, provider), do: {:fake, provider}
  defp fails(said), do: "printf '%s\\n' #{sh(said)} >&2\nexit 1\n"

  defp install(context, owner, {:fake, provider}) do
    fakes = context.fakes

    fake =
      case provider do
        "Codex" -> fakes.codex
        "Claude" -> fakes.claude
        _ -> fakes[@instances[provider]].bin
      end

    install(context, owner, "exec #{sh(fake)} \"$@\"\n")
  end

  defp install(context, owner, body) do
    folder =
      case owner do
        "Homebrew's" -> "homebrew/bin"
        "the operating system's" -> "usr/bin"
        "mise's" -> "mise/installs/#{context.clis.name}/latest/bin"
      end

    path = Path.join([context.clis.dir, folder, context.clis.name])
    script!(path, log(context, owner) <> "\n" <> body)
    put_in(context, [:clis, owner], path)
  end

  defp log(context, owner),
    do: ~s([ "$1" = "--version" ] || echo #{sh(owner)} >> #{sh(context.clis.log)})

  defp on_path(context, owner, place) do
    dir = Path.dirname(context.clis[owner])
    path = System.get_env("PATH")
    World.put_os_env("PATH", if(place == "first", do: "#{dir}:#{path}", else: "#{path}:#{dir}"))
    context
  end

  defp with_mise(context) do
    cli = context.clis["mise's"]

    mise =
      script!(Path.join(context.clis.dir, "mise/bin/mise"), """
      [ "$1 $2" = #{sh("which " <> context.clis.name)} ] && echo #{sh(cli)} && exit 0
      echo "$2 is not a mise bin" >&2
      exit 1
      """)

    World.put_app_env(:provider_cli_mise, mise)
    context
  end

  # Replaced rather than rewritten, as an installer does.
  defp script!(path, body) do
    File.mkdir_p!(Path.dirname(path))
    File.write!(path <> ".new", "#!/bin/sh\n" <> body)
    File.chmod!(path <> ".new", 0o755)
    File.rename!(path <> ".new", path)
    path
  end

  defp message(context, provider, title) do
    instance = @instances[provider]
    fields = if provider in ["Codex", "Claude"], do: %{}, else: %{"model" => "fake/one"}
    context = World.launch_on(context, title, instance, "hello", fields)
    World.await_runs(context, title, ["completed"], 15_000)
    context
  end

  defp look(context) do
    if context.clis.name == "codex", do: HalC2.Codex.Provider.load()
    {providers, context} = World.provider_list(context)
    Map.put(context, :providers, providers)
  end

  # A path as the provider list writes it: the home folder is `~`.
  defp shown(context, owner), do: HalC2.Acp.Stderr.redact(context.clis[owner])

  defp entry(context, provider),
    do: Enum.find(context.providers, &(&1["instanceId"] == @instances[provider]))

  defp starts(context) do
    case File.read(context.clis.log) do
      {:ok, body} -> String.split(body, "\n", trim: true)
      {:error, :enoent} -> []
    end
  end
end

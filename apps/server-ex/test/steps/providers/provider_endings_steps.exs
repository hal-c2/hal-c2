defmodule HalC2.Steps.Providers.Endings do
  @moduledoc """
  Steps for how a provider's process that dies mid-turn is told of (hal-c2#3706), the same
  for every provider but Claude, whose own are in `claude_steps.exs`.

  Each provider runs its scripted fake in a turn that never ends by itself. The step ends
  the fake by the pid its connection holds: with a signal, or by asking it to print and
  exit (`test/support/fake_death.py`).
  """
  use Cucumber.StepDefinition

  import ExUnit.Assertions

  alias HalC2.StreamState
  alias HalC2.Steps.Providers.AntigravityFixture
  alias HalC2.Test.{AcpFixtures, FakeAcp, Mc}
  alias HalC2.Test.Mc.World

  @hang %{"match" => "work on", "steps" => [%{"text" => "Working."}, %{"hang" => true}]}
  @answers ~w(assistant_message command_execution)
  @retry "Retry the turn; if it keeps failing, check the provider and server logs."

  step ~r/^(?<name>Codex|Cursor|Grok|OpenCode|Antigravity|Pi|Muse Code) is in the middle of a turn$/,
       %{args: [name]} = context do
    death = Path.join(Mc.tmp_dir(context.mc, "death"), "death.json")
    World.put_env("FAKE_DEATH", death)
    {context, registry, thread_id} = working(name, World.capture_log(context))

    # The turn is under way: its provider has answered with something.
    World.await_stream(thread_id, fn state ->
      Enum.any?(StreamState.list(state, "run"), &(&1["status"] == "running")) and
        Enum.any?(StreamState.list(state, "turn-item"), &(&1["type"] in @answers))
    end)

    [{runtime, _}] = Registry.lookup(registry, thread_id)
    %{sub: sub} = :sys.get_state(:sys.get_state(runtime).conn)

    Map.merge(context, %{
      dying: %{thread: thread_id, pid: HalC2.Subprocess.os_pid(sub), file: death}
    })
  end

  defp working("Codex", context) do
    context = World.fake_providers(context)
    context = World.launch_on(context, "Work", "codex", "say and wait Working.")
    {context, HalC2.Codex.Registry, World.thread_id(context, "Work")}
  end

  defp working("Cursor", context) do
    context = AcpFixtures.ready(context)

    credentials =
      Path.join([Application.fetch_env!(:hal_c2, :home), "provider-auth/cursor/cursor.json"])

    File.mkdir_p!(Path.dirname(credentials))
    File.write!(credentials, JSON.encode!(%{"apiKey" => "cursor-key"}))
    AcpFixtures.put_provider("cursor", %{"enabled" => true})
    AcpFixtures.check("cursor")
    context = AcpFixtures.launch(context, "Work", "cursor", "outlive the MC")
    {context, HalC2.Acp.Registry, context.threads["Work"]}
  end

  defp working("Antigravity", context),
    do: context |> AntigravityFixture.install([@hang]) |> sent(HalC2.Acp.Registry)

  defp working("Pi", context) do
    context
    |> FakeAcp.install_pi(%{}, enabled: true, turns: [@hang])
    |> sent(HalC2.Pi.Registry)
  end

  defp working("Muse Code", context) do
    Mc.ensure(HalC2.Mcp)
    waits = %{@hang | "steps" => [%{"text" => "Working."}, %{"waitInterrupt" => true}]}

    context
    |> FakeAcp.install_muse(%{}, enabled: true, turns: [waits])
    |> sent(HalC2.Muse.Registry)
  end

  defp working(name, context) do
    context
    |> FakeAcp.install(String.downcase(name), %{}, enabled: true, turns: [@hang])
    |> sent(HalC2.Acp.Registry)
  end

  defp sent(context, registry) do
    context = context |> FakeAcp.thread() |> FakeAcp.send_message("work on it")
    {context, registry, World.thread_id(context, context.thread)}
  end

  step ~r/^the (?:Codex|Cursor|Grok|OpenCode|Antigravity|Pi|Muse Code) process is killed with SIG(?<signal>[A-Z]+)$/,
       %{args: [signal]} = context do
    signal(context, signal)
  end

  step ~r/^the (?:Codex|Cursor|Grok|OpenCode|Antigravity|Pi|Muse Code) process exits with code (?<code>\d+)$/,
       %{args: [code]} = context do
    die(context, code, "")
  end

  step ~r/^the (?:Codex|Cursor|Grok|OpenCode|Antigravity|Pi|Muse Code) process prints "(?<says>[^"]+)" and exits with code (?<code>\d+)$/,
       %{args: [says, code]} = context do
    die(context, code, says)
  end

  defp die(context, code, says) do
    death = %{"code" => String.to_integer(code), "says" => says}
    File.write!(context.dying.file, JSON.encode!(death))
    signal(context, "USR2")
  end

  defp signal(%{dying: %{pid: pid}} = context, signal) do
    {_, 0} = System.cmd("kill", ["-#{signal}", Integer.to_string(pid)])
    context
  end

  # What the program printed ends the sentence; with nothing printed, what to do next does.
  step ~r/^the turn's failure is "(?<says>(?:Codex|Cursor|Grok|OpenCode|Antigravity|Pi|Muse Code) (?:was terminated|exited with) .+)"$/,
       %{args: [says]} = context do
    failure = if says =~ ": ", do: says, else: "#{says}. #{@retry}"

    sessions =
      World.await_stream(context.dying.thread, fn state ->
        if Enum.any?(StreamState.list(state, "run"), &(&1["status"] == "failed")),
          do: StreamState.list(state, "provider-session")
      end)

    assert Enum.map(sessions, & &1["lastError"]) == [failure]

    Map.put(
      context,
      :ending,
      String.replace(says, ~r/^(?:Codex|Cursor|Grok|OpenCode|Antigravity|Pi|Muse Code) /, "")
    )
  end

  step "the MC's log gives the same reason on one line", context do
    assert [line] =
             context
             |> World.logged()
             |> String.split("\n")
             |> Enum.filter(&(&1 =~ context.dying.thread))

    assert line =~ ~r/: the session ended during its turn: #{Regex.escape(context.ending)}$/
    context
  end
end

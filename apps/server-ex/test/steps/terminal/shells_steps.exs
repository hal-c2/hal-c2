defmodule HalC2.Steps.Terminal.Shells do
  @moduledoc """
  Steps for `features/terminal/sessions.feature`: which shell a terminal starts and
  what it is told, a terminal of a thread whose worktree is gone, whose saved output
  is read, and what settling a thread does to its terminals.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.Test.Mc.{Terminal, World}

  # --- the older layout's logs ------------------------------------------------------------

  @uuid "3b45b26e-8bda-401b-a0fd-470ca2bffaf3"

  step "two threads store terminal history in the same history directory", context do
    context = Terminal.ensure(context)
    :ok = HalC2.Terminal.put_scrollback("th-owner", "term-1", "the owner's output\n")

    # The other thread, by ids whose older log name takes the current layout's prefix.
    others = ["terminal:#{@uuid}", "Terminal_#{@uuid}", "TERMINAL:#{@uuid}:fork"]
    Map.put(context, :history_others, others)
  end

  step ~r/^a terminal lookup or cleanup resolves a legacy history name starting with "terminal_" in any letter case$/,
       context do
    {seen, context} =
      Enum.map_reduce(context.history_others, context, fn id, context ->
        log = older_log(id)
        assert String.downcase(Path.basename(log)) =~ ~r/^terminal_/
        File.write!(log, "another thread's output\n")

        {snapshot, context} = Terminal.open!(context, %{"threadId" => id})
        looked_up = File.read(log)

        {{:ok, _}, context} =
          World.call(context, "terminal.close", %{"threadId" => id, "deleteHistory" => true})

        {%{history: snapshot["history"], looked_up: looked_up, cleaned: File.read(log)}, context}
      end)

    Map.put(context, :legacy_lookups, seen)
  end

  step "the legacy lookup rejects that name so one thread can never read or delete another thread's history",
       context do
    assert length(context.legacy_lookups) == 3

    for seen <- context.legacy_lookups do
      refute seen.history =~ "another thread's output"
      assert seen.looked_up == {:ok, "another thread's output\n"}
      assert seen.cleaned == {:ok, "another thread's output\n"}
    end

    assert HalC2.Terminal.saved_scrollback("th-owner") == [{"term-1", "the owner's output\n"}]
    context
  end

  # The older layout named a log after the thread, what a file name cannot hold as `_`.
  defp older_log(thread_id) do
    name = String.replace(thread_id, ~r/[^a-zA-Z0-9._-]/, "_") <> ".log"
    Path.join([HalC2.Paths.state_dir(), "terminals", name])
  end
end

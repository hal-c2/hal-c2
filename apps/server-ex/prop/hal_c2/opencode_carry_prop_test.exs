defmodule HalC2.OpenCodeCarryPropTest do
  @moduledoc """
  One OpenCode session carried back and forth (`HalC2.PortableSessions`) between four
  machines, two with OpenCode 1 and two with OpenCode 2, going on in between, forgotten,
  and offered to an OpenCode that breaks (`test/support/fake_opencode_cli.py`).

  The model is what each machine keeps of the session: its messages, or nothing. A move
  carries it exactly where the destination has the same version, lacks the session and
  does not break; then it is there whole, in that machine's project. Every other move
  says it carried nothing and changes nothing on any machine, also where the destination
  wrongly says it lacks the session it has. The one exception is an OpenCode 2 that stores
  an import and fails before saying so: whose the session is cannot be told, so it stays.
  No move leaves a file of the conversation behind.

  Where a later step of the thread's import fails, the machine is as it was before the move,
  unless something happened to the session since, or it cannot be asked: then it stays, and
  so does a session that came from it. Of two moves that bring the session to one machine at
  the same time, the first ends as it would alone and the second carries nothing.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.{PortableSessions, StreamState}

  @moduletag timeout: :infinity
  @fake Path.expand("../../test/support/fake_acp.py", __DIR__)
  @id "ses_4afffffffffeABCDEFGHIJKLMN"
  @versions %{old_a: "1.19.0", old_b: "1.19.0", new_a: "2.4.5", new_b: "2.4.5"}
  @machines Map.keys(@versions)

  # Only OpenCode 2 answers an import wrongly with exit 0, so only its answer is checked.
  @only_two ["taken", "elsewhere", "short"]

  property "a move carries the session whole or changes nothing",
    numtests: HalC2.Prop.numtests(25),
    max_size: 14 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            home = HalC2.Prop.scratch_home("opencode_carry")
            HalC2.Prop.put_system_env("HAL_C2_TMPDIR", Path.join(home, "scratch"))
            for machine <- @machines, name <- ~w(shop store), do: File.mkdir_p!(at(machine, name))
            write(:old_a, [1])
            write(:new_a, [1])

            {history, state, result} = run_commands(__MODULE__, cmds)
            HalC2.Prop.stop_services()

            (result == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  def initial_state, do: %{held: %{old_a: [1], new_a: [1]}, next: 2}

  def command(state) do
    holder = oneof(Map.keys(state.held))

    # Mostly between machines of one version, or most moves would only hand over.
    moves =
      for from <- Map.keys(state.held), to <- @machines, from != to do
        {if(two?(from) == two?(to), do: 4, else: 1),
         {:call, __MODULE__, :carry, [from, to, fault(to)]}}
      end

    # A machine that has the session, or cannot read it, never gets as far as these do.
    broken =
      for from <- Map.keys(state.held),
          to <- @machines,
          imports?(state, from, to),
          command <- [
            {3, {:call, __MODULE__, :take_back, [from, to, since(), state.next]}},
            {2, {:call, __MODULE__, :overlap, [from, to, breaks(to)]}}
          ],
          do: command

    frequency(
      [
        {6, frequency(moves)},
        {3, {:call, __MODULE__, :say, [holder, state.next]}},
        {2, {:call, __MODULE__, :forget, [holder]}}
      ] ++ broken
    )
  end

  # What happens between the session's import and the end of the thread's: nothing, a
  # message, a rewind, a session that comes from it, a second move of it, or an OpenCode
  # that no longer answers.
  defp since, do: frequency([{4, nil}, {5, oneof([:said, :rewound, :child, :again, :locked])}])

  # How the first of two moves at once ends.
  defp breaks(to),
    do: oneof([nil, "half", "late"] ++ if(two?(to), do: @only_two, else: []))

  # A machine that wrongly says it lacks the session is as likely as a sound one: the move
  # then goes on to an import, which is where the machine's own copy could be lost.
  defp fault(to) do
    frequency([
      {4, nil},
      {4, oneof(["forgets", "forgets,half", "forgets,late"])},
      {2, oneof(["half", "late", "locked"] ++ if(two?(to), do: @only_two, else: []))}
    ])
  end

  # A session of one message is whole in a "short" import.
  def precondition(state, {:call, _, :carry, [from, to, fault]}),
    do:
      from != to and Map.has_key?(state.held, from) and (fault not in @only_two or two?(to)) and
        (fault != "short" or length(state.held[from]) > 1)

  def precondition(state, {:call, _, :overlap, [from, to, fault]}),
    do:
      Map.has_key?(state.held, from) and imports?(state, from, to) and
        precondition(state, {:call, __MODULE__, :carry, [from, to, fault]})

  # A session of one message has none to take back.
  def precondition(state, {:call, _, :take_back, [from, to, since, _n]}),
    do:
      Map.has_key?(state.held, from) and imports?(state, from, to) and
        (since != :rewound or length(state.held[from]) > 1)

  # The last copy stays, or there would be nothing left to move.
  def precondition(state, {:call, _, :forget, [machine]}),
    do: Map.has_key?(state.held, machine) and map_size(state.held) > 1

  def precondition(state, {:call, _, :say, [machine, _n]}), do: Map.has_key?(state.held, machine)

  def next_state(state, _result, {:call, _, :say, [machine, n]}),
    do: %{state | held: Map.update!(state.held, machine, &(&1 ++ [n])), next: state.next + 1}

  def next_state(state, _result, {:call, _, :forget, [machine]}),
    do: %{state | held: Map.delete(state.held, machine)}

  def next_state(state, _result, {:call, _, :carry, [from, to, _fault]} = call) do
    if carries?(state, call) or stays?(state, call),
      do: %{state | held: Map.put(state.held, to, state.held[from])},
      else: state
  end

  def next_state(state, _result, {:call, _, :overlap, [from, to, fault]}),
    do: next_state(state, nil, {:call, __MODULE__, :carry, [from, to, fault]})

  def next_state(state, _result, {:call, _, :take_back, [from, to, since, n]}) do
    session = state.held[from]

    held =
      case since do
        since when since in [nil, :again] -> state.held
        :said -> Map.put(state.held, to, session ++ [n])
        :rewound -> Map.put(state.held, to, Enum.take(session, 1))
        since when since in [:child, :locked] -> Map.put(state.held, to, session)
      end

    %{state | held: held, next: max(state.next, n + 1)}
  end

  def postcondition(state, call, result) do
    expected = next_state(state, nil, call).held

    carried_ok? =
      case call do
        {:call, _, :carry, _} ->
          result.carried == carries?(state, call)

        {:call, _, :overlap, args} ->
          result.carried == {carries?(state, {:call, __MODULE__, :carry, args}), false}

        {:call, _, :take_back, [_, _, since, _]} ->
          result.carried and result.child == (since == :child)

        _ ->
          true
      end

    carried_ok? and result.held == expected and result.left == []
  end

  defp carries?(state, {:call, _, :carry, [from, to, fault]}),
    do: imports?(state, from, to) and fault in [nil, "forgets"]

  # The session is there, but nobody can say that this move brought it.
  defp stays?(state, {:call, _, :carry, [from, to, fault]}),
    do: imports?(state, from, to) and two?(to) and fault in ["late", "forgets,late"]

  defp imports?(state, from, to),
    do: two?(from) == two?(to) and not Map.has_key?(state.held, to)

  defp two?(machine), do: String.starts_with?(@versions[machine], "2.")

  # --- the commands, each answering what every machine then keeps --------------------

  def carry(from, to, fault) do
    session = export(from)
    use_opencode(to, fault)
    carried = carried?(place(session, from, to))
    Map.put(world(), :carried, carried)
  end

  # The second move begins and ends while the first is at its import, and only the first
  # has the `fault`.
  def overlap(from, to, fault) do
    session = export(from)
    fifos = [at_import, go] = for name <- ["at-import", "go"], do: at(to, "store/#{name}")
    {_, 0} = System.cmd("mkfifo", fifos)
    use_opencode(to, Enum.join(["held" | List.wrap(fault)], ","))
    first = Task.async(fn -> carried?(place(session, from, to)) end)
    {"held\n", 0} = System.cmd("timeout", ["30", "cat", at_import])
    second = carried?(place(session, from, to))
    {_, 0} = System.cmd("timeout", ["30", "sh", "-c", ~s(echo > "$1"), "sh", go])
    first = Task.await(first, 60_000)
    for file <- [at(to, "store/held") | fifos], do: File.rm!(file)
    Map.put(world(), :carried, {first, second})
  end

  # The session is placed, `since` happens, and then a later step of the import fails.
  def take_back(from, to, since, n) do
    session = export(from)
    use_opencode(to, nil)
    {placed, []} = place(session, from, to)

    case since do
      nil ->
        :ok

      :said ->
        write(to, read(to) ++ [n])

      :rewound ->
        write(to, Enum.take(read(to), 1))

      :child ->
        for {ext, text} <- child(to), do: File.write!(at(to, "store/ses_child#{ext}"), text)

      :again ->
        {nil, []} = place(session, from, to)

      :locked ->
        use_opencode(to, "locked")
    end

    :ok = PortableSessions.unplace(placed)
    kept = for {ext, _} <- child(to), File.rm(at(to, "store/ses_child#{ext}")) == :ok, do: ext
    Map.merge(world(), %{carried: carried?({placed, []}), child: length(kept) == 3})
  end

  defp child(machine), do: [{".json", "[]"}, {".dir", at(machine, "shop")}, {".parent", @id}]

  defp place(session, from, to) do
    archive = %{"thread" => %{"machine" => to_string(from)}}
    PortableSessions.place(session, at(to, "shop"), archive, nil)
  end

  defp carried?({%{"carriedSession" => %{"nativeId" => @id}}, []}), do: true
  defp carried?({nil, []}), do: false

  def say(machine, n) do
    write(machine, read(machine) ++ [n])
    world()
  end

  def forget(machine) do
    for name <- ["#{@id}.json", "#{@id}.dir"], do: File.rm!(at(machine, "store/#{name}"))
    world()
  end

  defp world do
    held = for machine <- @machines, said = read(machine), into: %{}, do: {machine, said}
    files = Path.join(Application.get_env(:hal_c2, :home), "scratch/**") |> Path.wildcard()
    %{held: held, left: Enum.filter(files, &File.regular?/1)}
  end

  # The numbers of the messages `machine` keeps, nil without the session, or what is
  # wrong with it: a session in another folder is not the machine's project's.
  defp read(machine) do
    with {:ok, text} <- File.read(at(machine, "store/#{@id}.json")) do
      said =
        for %{"info" => %{"id" => "msg_" <> n}} <- JSON.decode!(text), do: String.to_integer(n)

      dir = File.read!(at(machine, "store/#{@id}.dir"))
      if dir == at(machine, "shop"), do: said, else: {:elsewhere, dir, said}
    else
      _ -> nil
    end
  end

  defp write(machine, numbers) do
    messages =
      for n <- numbers do
        %{
          "info" => %{"id" => "msg_#{n}", "role" => "user", "sessionID" => @id},
          "parts" => [%{"type" => "text", "text" => "message #{n}"}]
        }
      end

    File.write!(at(machine, "store/#{@id}.json"), JSON.encode!(messages))
    File.write!(at(machine, "store/#{@id}.dir"), at(machine, "shop"))
  end

  defp at(machine, name),
    do: Path.join([Application.get_env(:hal_c2, :home), to_string(machine), name])

  # Each command starts with no import on record, which is what "forgets" goes by.
  defp use_opencode(machine, fault) do
    File.rm(at(machine, "store/imports.jsonl"))

    env =
      ["FAKE_ACP_SESSIONS=" <> at(machine, "store"), "FAKE_ACP_VERSION=" <> @versions[machine]] ++
        if(fault, do: ["FAKE_OPENCODE_FAULT=" <> fault], else: [])

    HalC2.Prop.put_env(:acp_commands, %{"opencode" => ["env"] ++ env ++ ["python3", @fake]})
  end

  # What `machine` exports, as the archive hands it to the destination.
  defp export(machine) do
    use_opencode(machine, nil)

    provider_thread = %{
      "id" => "pt",
      "driver" => "opencode",
      "nativeThreadRef" => %{"nativeId" => @id}
    }

    state = %{StreamState.new() | entities: %{"provider-thread" => %{"pt" => provider_thread}}}
    thread = %{"id" => "t1", "activeProviderThreadId" => "pt"}

    case PortableSessions.export(state, thread, at(machine, "shop")) do
      %{"files" => files} = session ->
        files = for {name, {:data, data}} <- files, do: %{"fileName" => name, "data" => data}
        %{session | "files" => files}

      # Nothing to carry: the move hands the conversation over.
      nil ->
        nil
    end
  end
end

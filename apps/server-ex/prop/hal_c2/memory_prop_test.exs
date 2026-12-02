for file <- ~w(guard graph memory),
    do: Code.require_file("../../../../plugins/memory/mc/#{file}.ex", __DIR__)

defmodule HalC2.MemoryPropTest do
  @moduledoc """
  The memory plugin's process (`plugins/memory/mc/memory.ex`) as a state machine:
  turns starting (a new conversation or not, with earlier turns that took in outside
  content or not), agents calling tools that bring outside content in or do not, turn
  events dropped (with events the feed still held that may have been sent before
  them), the feed going down and a new one taking its place, agents writing (with the turn feed caught up or not), the user
  approving, rejecting, editing, adding, deleting and forgetting on the page, the
  plugin restarting, and restarting over a file that is not memory, then reading it
  again or starting afresh.

  After every step the graph holds exactly the model's facts, each with its trust
  tier, and the review queue exactly the model's proposals, in order: a write is kept
  only from a thread whose conversation the plugin followed from its start and that
  took in nothing from outside, and only with the feed caught up; everything else
  waits for the user. Nothing kept holds a secret. What is on disk reads back as the
  graph. Held memory refuses every change, the page's included, and starting afresh
  keeps the unreadable file it was given and never gives a proposal an id one had
  before. An approval or rejection a page sends for a proposal of memory set aside
  does nothing.

  Turn events reach the plugin from a feed process of the test's, as the MC's feed
  calls the plugin's `observe/2`, with the thread's earlier turns judged as the
  command says rather than read from a host.

  The tools' MCP side, scopes keyed by remote and the host are covered by
  `features/plugins/memory.feature`.
  """
  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2Plugins.Memory

  @api "git:github.com/acme/api"
  @titles %{"user" => "You", @api => "acme/api"}
  @secret "Deploy with ghp_abcdefghijklmnopqrstuvwxyz0123"
  # What each text is once kept, written out rather than computed by the guard.
  @kept %{
    "Issues JWTs" => "Issues JWTs",
    "Bills monthly" => "Bills monthly",
    @secret => "Deploy with [redacted]"
  }
  # The tools agents call, and whether each brings outside content in.
  @tools %{
    "WebFetch" => true,
    "mcp__github__get_issue" => true,
    "hal-c2.preview_navigate" => true,
    "Bash" => false,
    "mcp__hal-c2__memory_search" => false
  }

  property "memory keeps what the model says, and only from threads it may trust",
    numtests: HalC2.Prop.numtests(60) do
    trap_exit do
      forall cmds <- commands(__MODULE__) do
        home = HalC2.Prop.scratch_home("memory")
        Process.put(:home, home)
        Process.put(:feed, feed())
        Process.put(:issued, MapSet.new())
        Process.put(:unreadable, 0)
        Process.put(:kept, [])
        Process.put(:set_aside, [])
        HalC2.Prop.start_services([{Memory, %{}}])

        {history, state, result} =
          try do
            run_commands(__MODULE__, cmds)
          after
            HalC2.Prop.stop_services()
            Process.exit(Process.get(:feed), :kill)
          end

        (result == :ok)
        |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
        |> aggregate(command_names(cmds))
      end
    end
  end

  # --- the model ---------------------------------------------------------------------------

  # threads: what the plugin knows of each thread it follows, :clean or :tainted;
  # facts: {scope, entity} => [{content, tier}]; pending: [{scope, entity, content}];
  # unsure: how many of the next events the feed delivers may have been sent before
  # events it dropped; set_aside: how many proposals were waiting in memory a restart
  # over an unreadable file set aside.
  def initial_state,
    do: %{threads: %{}, facts: %{}, pending: [], held: false, unsure: 0, set_aside: 0}

  defp thread, do: elements(~w(t1 t2))
  defp scope, do: elements(["user", @api])
  defp entity, do: elements(~w(auth billing))
  defp text, do: elements(Map.keys(@kept))

  def command(s) do
    frequency(
      [
        {3, {:call, __MODULE__, :start_turn, [thread(), boolean(), boolean()]}},
        {3, {:call, __MODULE__, :tool, [thread(), elements(Map.keys(@tools))]}},
        {1, {:call, __MODULE__, :dropped, [integer(0, 2)]}},
        {1, {:call, __MODULE__, :feed_restart, []}},
        {6,
         {:call, __MODULE__, :write,
          [thread(), scope(), entity(), text(), elements([:ok, :busy])]}},
        {2, {:call, __MODULE__, :add, [scope(), entity(), text()]}},
        {2, {:call, __MODULE__, :delete, [scope(), entity()]}},
        {1, {:call, __MODULE__, :forget, [scope()]}},
        {1, {:call, __MODULE__, :restart, []}},
        {1, {:call, __MODULE__, :restart_unreadable, []}},
        {1, {:call, __MODULE__, :read_again, []}},
        {1, {:call, __MODULE__, :start_afresh, []}}
      ] ++
        if(s.pending == [],
          do: [],
          else: [
            {3, {:call, __MODULE__, :approve, [integer(0, length(s.pending) - 1)]}},
            {2, {:call, __MODULE__, :reject, [integer(0, length(s.pending) - 1)]}}
          ]
        ) ++
        if(s.set_aside == 0,
          do: [],
          else: [
            {2,
             {:call, __MODULE__, :stale,
              [elements(["approve", "reject"]), integer(0, s.set_aside - 1)]}}
          ]
        ) ++
        if(s.facts == %{},
          do: [],
          else: [{2, {:call, __MODULE__, :edit, [elements(Map.keys(s.facts)), text()]}}]
        )
    )
  end

  def precondition(s, {:call, _, name, [index]}) when name in [:approve, :reject],
    do: index < length(s.pending)

  def precondition(s, {:call, _, :stale, [_, index]}), do: index < s.set_aside
  def precondition(s, {:call, _, :edit, [at, _]}), do: Map.has_key?(s.facts, at)
  def precondition(_s, _call), do: true

  def next_state(s, _result, {:call, _, name, args}), do: step(s, name, args) |> elem(0)

  # `{state, outcome}`: the model after a command, and what the command answers.
  # A start the feed may have sent before events it dropped is followed by events of
  # the thread the plugin never heard.
  defp step(s, :start_turn, [t, new?, outside_before?]) do
    taint =
      cond do
        s.unsure > 0 -> :tainted
        new? -> :clean
        Map.has_key?(s.threads, t) -> s.threads[t]
        outside_before? -> :tainted
        true -> :clean
      end

    {heard(put_in(s.threads[t], taint)), :ok}
  end

  defp step(s, :tool, [t, tool]) do
    if @tools[tool], do: {heard(put_in(s.threads[t], :tainted)), :ok}, else: {heard(s), :ok}
  end

  # The event carrying the drop, and the `waiting` behind it, may have been sent first.
  defp step(s, :dropped, [waiting]),
    do: {heard(%{missed(s) | unsure: max(s.unsure, waiting + 1)}), :ok}

  # What the feed held is lost, and what was sent while there was none.
  defp step(s, :feed_restart, []), do: {%{missed(s) | unsure: 0}, :ok}

  defp step(%{held: true} = s, name, _args)
       when name in [:write, :add, :delete, :forget, :approve, :reject, :edit],
       do: {s, :error}

  defp step(s, :write, [t, scope, entity, text, fed]) do
    if fed == :ok and s.threads[t] == :clean,
      do: {remember(s, {scope, entity}, @kept[text], "agent"), :kept},
      else: {%{s | pending: s.pending ++ [{scope, entity, @kept[text]}]}, :pending}
  end

  defp step(s, :add, [scope, entity, text]) do
    if exists?(s, scope),
      do: {remember(s, {scope, entity}, @kept[text], "human-approved"), :ok},
      else: {s, :error}
  end

  defp step(s, :delete, [scope, entity]) do
    if exists?(s, scope),
      do: {%{s | facts: Map.delete(s.facts, {scope, entity})}, :ok},
      else: {s, :error}
  end

  # Nothing of a forgotten scope remains, what waits for it included.
  defp step(s, :forget, [scope]),
    do:
      {%{
         s
         | facts: Map.reject(s.facts, fn {{key, _}, _} -> key == scope end),
           pending: Enum.reject(s.pending, &(elem(&1, 0) == scope))
       }, :ok}

  defp step(s, :approve, [index]) do
    {{scope, entity, content}, pending} = List.pop_at(s.pending, index)
    {remember(%{s | pending: pending}, {scope, entity}, content, "human-approved"), :ok}
  end

  defp step(s, :reject, [index]), do: {%{s | pending: List.delete_at(s.pending, index)}, :ok}

  defp step(s, :edit, [at, text]) do
    [_ | rest] = s.facts[at]
    {put_in(s.facts[at], [{@kept[text], "human-approved"} | rest]), :ok}
  end

  # The plugin forgets the threads it followed; memory stays.
  defp step(s, :restart, []), do: {%{s | threads: %{}, unsure: 0}, :ok}

  defp step(s, :restart_unreadable, []),
    do: {%{initial_state() | held: true, set_aside: s.set_aside + length(s.pending)}, :ok}

  # Held or not, a proposal of memory set aside is no proposal here.
  defp step(s, :stale, [_action, _index]), do: {s, :error}
  defp step(%{held: true} = s, :read_again, []), do: {s, :error}
  defp step(s, :read_again, []), do: {s, :ok}
  defp step(s, :start_afresh, []), do: {%{s | held: false}, :ok}

  defp heard(s), do: %{s | unsure: max(s.unsure - 1, 0)}
  defp missed(s), do: %{s | threads: Map.new(s.threads, &{elem(&1, 0), :tainted})}

  # A fact the entity holds word for word is not added again.
  defp remember(s, at, content, tier) do
    facts = s.facts[at] || []

    if Enum.any?(facts, &(elem(&1, 0) == content)),
      do: s,
      else: put_in(s.facts[at], facts ++ [{content, tier}])
  end

  # The user's memory always is; a project's while it holds something.
  defp exists?(s, scope),
    do: scope == "user" or Enum.any?(Map.keys(s.facts), &(elem(&1, 0) == scope))

  def postcondition(s, {:call, _, name, args}, result) do
    {next, outcome} = step(s, name, args)
    state = :sys.get_state(Memory)

    answered?(outcome, result) and facts(state.graph) == next.facts and
      pending(state.graph) == next.pending and state.held != nil == next.held and
      not (JSON.encode!(state.graph) =~ "ghp_") and on_disk?(state) and
      (name != :start_afresh or not s.held or unreadable_kept?(result)) and fresh_id?(result)
  end

  # A proposal's id was never another's, before starting afresh or after.
  defp fresh_id?({:ok, %{"pending" => id}}) do
    issued = Process.get(:issued)
    Process.put(:issued, MapSet.put(issued, id))
    not MapSet.member?(issued, id)
  end

  defp fresh_id?(_result), do: true

  defp answered?(:kept, {:ok, answer}), do: Map.has_key?(answer, "created")
  defp answered?(:pending, {:ok, answer}), do: is_binary(answer["pending"])
  defp answered?(:ok, result), do: result == :ok or match?({:ok, _}, result)
  defp answered?(:error, result), do: match?({:error, message} when is_binary(message), result)
  defp answered?(_outcome, _result), do: false

  defp facts(graph) do
    for {key, scope} <- graph["scopes"],
        {name, entity} <- scope["entities"],
        entity["observations"] != [],
        into: %{},
        do: {{key, name}, Enum.map(entity["observations"], &{&1["content"], &1["tier"]})}
  end

  defp pending(graph) do
    for p <- graph["pending"],
        entity <- p["input"]["entities"],
        content <- entity["observations"],
        do: {p["scope"], entity["name"], content}
  end

  # Memory that is not held is on disk as the server has it, once it has changed.
  defp on_disk?(%{held: held}) when held != nil, do: true

  defp on_disk?(state) do
    case File.read(file()) do
      {:ok, text} ->
        JSON.decode!(text) == state.graph

      {:error, :enoent} ->
        Map.delete(state.graph, "gen") == Map.delete(HalC2Plugins.Memory.Graph.new(), "gen")
    end
  end

  # The file set aside is the one memory could not read, and every file set aside
  # before is still there as it was.
  defp unreadable_kept?({:ok, %{"keptAs" => "memory.json.unreadable-" <> _ = kept}}) do
    dir = Path.dirname(file())
    Process.put(:kept, [unreadable() | Process.get(:kept)])

    aside =
      for name <- File.ls!(dir),
          String.starts_with?(name, "memory.json.unreadable-"),
          into: MapSet.new(),
          do: File.read!(Path.join(dir, name))

    File.read(Path.join(dir, kept)) == {:ok, unreadable()} and
      Enum.all?(Process.get(:kept), &MapSet.member?(aside, &1))
  end

  defp unreadable_kept?(_result), do: false

  defp unreadable, do: "not memory #{Process.get(:unreadable)}"

  defp file, do: Path.join(HalC2.Plugins.Host.data_dir("memory"), "memory.json")

  # --- the commands -----------------------------------------------------------------------

  # As `Memory.observe/2` does in the feed, with the thread's earlier turns judged as
  # the command says.
  def start_turn(t, new?, outside_before?) do
    event = %{
      "type" => "turn.started",
      "threadId" => t,
      "provider" => "codex",
      "model" => "gpt-5.4",
      "newConversation" => new?
    }

    judged = if outside_before?, do: {:tainted, "it called WebFetch"}, else: :clean

    fed(fn ->
      case GenServer.call(Memory, {:heard, event}) do
        :ok -> :ok
        {:judge, ^t} -> GenServer.call(Memory, {:judged, t, judged})
      end
    end)
  end

  def tool(t, tool),
    do:
      fed(fn ->
        GenServer.call(
          Memory,
          {:heard, %{"type" => "turn.item", "threadId" => t, "tool" => tool}}
        )
      end)

  def dropped(waiting) do
    event = %{
      "type" => "turn.item",
      "threadId" => "t0",
      "tool" => "Read",
      "dropped" => 1,
      "waiting" => waiting
    }

    fed(fn -> GenServer.call(Memory, {:heard, event}) end)
  end

  # The feed goes down, and a new one starts.
  def feed_restart do
    old = Process.get(:feed)
    ref = Process.monitor(old)
    Process.exit(old, :kill)

    receive do
      {:DOWN, ^ref, :process, ^old, _} -> :ok
    end

    Process.put(:feed, feed())
    :ok
  end

  defp feed, do: spawn(fn -> feed_loop() end)

  defp feed_loop do
    receive do
      {:run, fun, from, ref} ->
        send(from, {ref, fun.()})
        feed_loop()
    end
  end

  # Runs `fun` in the feed; a feed that crashed doing it answers with how.
  defp fed(fun) do
    feed = Process.get(:feed)
    ref = Process.monitor(feed)
    send(feed, {:run, fun, self(), ref})

    receive do
      {^ref, result} ->
        Process.demonitor(ref, [:flush])
        result

      {:DOWN, ^ref, :process, _, reason} ->
        {:crashed, reason}
    end
  end

  # As the write tools call the server once the input passed the graph's check.
  def write(t, scope, entity, text, fed) do
    change = %{"entities" => [%{"name" => entity, "type" => "service", "observations" => [text]}]}
    {:ok, input, _} = HalC2Plugins.Memory.Graph.check("create", change)
    by = %{"threadId" => t, "threadTitle" => t}
    GenServer.call(Memory, {:write, t, fed, scope, @titles[scope], "create", input, by})
  end

  def add(scope, entity, text),
    do: Memory.call("add", %{"key" => scope, "entity" => entity, "content" => text}, %{})

  def delete(scope, entity),
    do: Memory.call("delete", %{"key" => scope, "entities" => [entity]}, %{})

  def forget(scope), do: Memory.call("forget", %{"key" => scope}, %{})
  def approve(index), do: Memory.call("approve", %{"id" => proposal(index)}, %{})
  def reject(index), do: Memory.call("reject", %{"id" => proposal(index)}, %{})

  def edit({scope, entity}, text) do
    graph = :sys.get_state(Memory).graph
    [first | _] = graph["scopes"][scope]["entities"][entity]["observations"]
    Memory.call("edit", %{"key" => scope, "id" => first["id"], "content" => text}, %{})
  end

  def restart, do: HalC2.Prop.restart_service(Memory)

  def restart_unreadable do
    waiting = Enum.map(:sys.get_state(Memory).graph["pending"], & &1["id"])
    Process.put(:set_aside, Process.get(:set_aside) ++ waiting)
    Process.put(:unreadable, Process.get(:unreadable) + 1)
    HalC2.Prop.restart_service(Memory, fn -> File.write!(file(), unreadable()) end)
  end

  # The page's approve or reject of the `index`th proposal waiting when memory was set aside.
  def stale(action, index),
    do: Memory.call(action, %{"id" => Enum.at(Process.get(:set_aside), index)}, %{})

  def read_again, do: Memory.call("readAgain", %{}, %{})
  def start_afresh, do: Memory.call("startAfresh", %{}, %{})

  # The id of the `index`th proposal waiting, or one that is not there while held.
  defp proposal(index) do
    case Enum.at(:sys.get_state(Memory).graph["pending"], index) do
      %{"id" => id} -> id
      nil -> "p0"
    end
  end
end

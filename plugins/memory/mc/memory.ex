defmodule HalC2Plugins.Memory do
  @moduledoc """
  Memory every agent shares, whatever its provider: a graph of entities, the relations
  between them and observations about them (`HalC2Plugins.Memory.Graph`), which agents
  search, read and change through this plugin's agent tools in HAL-C2's MCP server.

  Each observation keeps where it came from: the thread, provider and model that wrote
  it, when, and how far to trust it. Memory has two scopes: the user's, which every
  thread reads, and each project's, keyed by the project's git remote so every clone
  and worktree of a repository shares it (`HalC2Plugins.Memory.Guard.project_key/2`).

  The plugin hears every turn (`observe/2`). A thread whose turn called a tool that
  brings outside content into the conversation (`Guard.external?/1`) may still read,
  but what it writes waits as a proposal the user approves or rejects on the Memory
  page, until its agent starts a new conversation that is handed nothing of the old one.
  A thread it delegated to, a fork that carries that conversation on, and a thread a
  fork is merged back into wait with it. So does what a thread writes when
  the plugin cannot tell: it did not follow the thread's turn from its start, or it
  missed turn events. Secrets are redacted before anything is kept.

  The graph is kept in `memory.json` in the plugin's data directory, written whole
  after each change. A file that cannot be read is left as it is and memory is held:
  the tools refuse until the user reads it again or starts afresh on the page, which
  keeps the unreadable file beside the new one.

  The page follows the `memory` topic, a summary of the scopes and the proposals
  waiting (`summary/1`), and asks for a scope's contents by `call("scope", ...)`.
  """
  @behaviour HalC2.Plugins.Extension
  use GenServer

  require Logger

  alias HalC2.Plugins.Host
  alias HalC2Plugins.Memory.{Graph, Guard}

  @id "memory"
  @file_name "memory.json"
  @topic "memory"
  # Why a thread waits for what a thread that delegated it took in.
  @delegated "the thread that delegated it took in outside content"
  # Why a fork waits for what its source carried that the turns it copied do not show.
  @forked "the conversation it was forked from took in outside content"
  @source_gone "the conversation it was forked from is no longer here to judge"
  @untold "the memory plugin cannot tell what reached the conversation it was forked from"
  @missed "the memory plugin missed some of what agents did"
  # Why a thread waits for what the forks merged back into it handed over.
  @merged "a fork merged back into it took in outside content"
  @unmerged "the memory plugin cannot judge a fork merged back into it"
  @imported "the memory plugin cannot read the history it was imported with"
  # The taints neither a turn of the thread's own nor its merge-backs show.
  @unshown [@delegated, @forked, @source_gone, @untold, @missed]
  # What stays known of a thread whichever conversation it is in and however often it is
  # judged: what its earlier conversations took in (`put_passed/3`), what turns dropped by
  # a rewind did (`judge/3`), and whether events of it may have been missed.
  @lasting ~w(passed dropped missed)
  # How long a project's memory key is trusted before its remote is read again.
  @project_ttl_ms 10 * 60_000

  @read_tools ~w(memory_search memory_open memory_read)
  @write_ops %{
    "memory_create" => "create",
    "memory_add_observations" => "observe",
    "memory_delete" => "delete"
  }

  # --- extension ------------------------------------------------------------------------

  @impl HalC2.Plugins.Extension
  def start_link(settings), do: GenServer.start_link(__MODULE__, settings, name: __MODULE__)

  @impl HalC2.Plugins.Extension
  def validate_settings(_settings), do: :ok

  @doc """
  The flow node types this plugin offers (`memory.extract`, `memory.save`,
  `memory.search` and `memory.read`), as its manifest declares.
  """
  @impl HalC2.Plugins.Extension
  def node_types do
    [
      HalC2Plugins.Memory.Nodes.Extract,
      HalC2Plugins.Memory.Nodes.Save,
      HalC2Plugins.Memory.Nodes.Search,
      HalC2Plugins.Memory.Nodes.Read
    ]
  end

  @impl HalC2.Plugins.Extension
  def call("scope", %{"key" => key}, _context) when is_binary(key),
    do: GenServer.call(__MODULE__, {:scope, key})

  def call("approve", %{"id" => id}, _context) when is_binary(id),
    do: GenServer.call(__MODULE__, {:approve, id})

  def call("reject", %{"id" => id}, _context) when is_binary(id),
    do: GenServer.call(__MODULE__, {:reject, id})

  def call("edit", %{"key" => key, "id" => id, "content" => content}, _context)
      when is_binary(key) and is_binary(id),
      do: GenServer.call(__MODULE__, {:edit, key, id, content})

  def call("delete", %{"key" => key} = input, _context) when is_binary(key) do
    with {:ok, input, _} <- Graph.check("delete", Map.delete(input, "key")),
         do: GenServer.call(__MODULE__, {:user_write, key, "delete", input})
  end

  def call("add", %{"key" => key, "entity" => entity, "content" => content} = input, _context)
      when is_binary(key) do
    change = %{
      "entities" => [%{"name" => entity, "type" => input["type"], "observations" => [content]}]
    }

    with {:ok, change, _} <- Graph.check("create", change),
         do: GenServer.call(__MODULE__, {:user_write, key, "create", change})
  end

  def call("forget", %{"key" => key}, _context) when is_binary(key),
    do: GenServer.call(__MODULE__, {:forget, key})

  def call("readAgain", _input, _context), do: GenServer.call(__MODULE__, :read_again)
  def call("startAfresh", _input, _context), do: GenServer.call(__MODULE__, :start_afresh)
  def call(method, _input, _context), do: {:error, "memory has no method #{method}."}

  # --- flow node helpers ----------------------------------------------------------------

  @doc false
  # Checks whether run `run_id` of `thread_id` is one of the conversation the plugin
  # follows now, untainted, for flow extraction, waiting first for the synchronous turn
  # feed to catch up (`Host.await_feed/1`). A run of an earlier conversation, or one the
  # plugin did not hear start, is skipped: the thread's record is another conversation's.
  # One handed the earlier conversation goes on with it, and with what that took in.
  # Answers that run's provider and model, and the mark of memory now (`flow_save/6`).
  def inspect_thread(thread_id, run_id)
      when is_binary(thread_id) and thread_id != "" and is_binary(run_id) and run_id != "" do
    fed = Host.await_feed(@id)
    GenServer.call(__MODULE__, {:inspect_thread, thread_id, run_id, fed})
  end

  def inspect_thread(thread_id, _run_id) when is_binary(thread_id) and thread_id != "",
    do: {:skip, "turn names no run"}

  def inspect_thread(_thread_id, _run_id), do: {:skip, "turn has no thread"}

  @doc false
  # The answer run `run_id` of `thread_id` ended with, read for `memory.extract` so a
  # flow need not keep the turn's text among its run's outputs.
  def turn_answer(thread_id, run_id), do: Host.turn_answer(@id, thread_id, run_id)

  @doc false
  # Resolves a single write scope (`"user"` or `"project"`) to `{:ok, key, title}`.
  def resolve_scope("user", _project_id, _thread_id), do: {:ok, "user", "You"}

  def resolve_scope(scope, project_id, thread_id) when scope in [nil, "", "project"] do
    cond do
      is_binary(project_id) and project_id != "" ->
        project_by_id(project_id)

      is_binary(thread_id) and thread_id != "" ->
        project(thread_id)

      true ->
        {:error, "This turn has no project memory; choose scope user."}
    end
  end

  def resolve_scope(scope, _project_id, _thread_id),
    do: {:error, "scope is user or project, not #{inspect(scope)}."}

  @doc false
  # Resolves read scopes (`"user"`, `"project"`, or `"both"`) to `{:ok, [{key, title}]}`.
  def resolve_read_scopes("user", _project_id, _thread_id), do: {:ok, [{"user", "You"}]}

  def resolve_read_scopes("project", project_id, thread_id) do
    with {:ok, key, title} <- resolve_scope("project", project_id, thread_id),
         do: {:ok, [{key, title}]}
  end

  def resolve_read_scopes(scope, project_id, thread_id) when scope in [nil, "", "both"] do
    user = {"user", "You"}

    case resolve_scope("project", project_id, thread_id) do
      {:ok, key, title} -> {:ok, [user, {key, title}]}
      {:error, _} -> {:ok, [user]}
    end
  end

  def resolve_read_scopes(scope, _project_id, _thread_id),
    do: {:error, "scope is user, project or both, not #{inspect(scope)}."}

  @doc false
  def thread_title_for(thread_id, fallback \\ nil) do
    case is_binary(thread_id) && thread_id != "" && thread_title(thread_id) do
      title when is_binary(title) and title != "" ->
        title

      _ ->
        if is_binary(fallback) and String.trim(fallback) != "",
          do: fallback |> String.trim() |> Guard.redact() |> elem(0)
    end
  end

  @doc false
  # Persists a checked change from `memory.save` with the graph's held/save/publish rules.
  # `mark` is memory's as `inspect_thread/2` read the turn: a change to a scope forgotten
  # since is refused, as Forget all drops the proposals waiting on the Memory page. A
  # change memory keeps but could not write to disk is an error saying so.
  def flow_save(key, title, op, input, by, mark \\ nil),
    do: GenServer.call(__MODULE__, {:flow_save, key, title, op, input, by, mark})

  @doc false
  def flow_search(scopes, query) do
    keys = Enum.map(scopes, &elem(&1, 0))

    with {:ok, found} <- read("memory_search", keys, %{"query" => query}) do
      {:ok, Map.put(found, "scopes", Map.new(scopes))}
    end
  end

  @doc false
  def flow_read(scopes, observations) do
    keys = Enum.map(scopes, &elem(&1, 0))

    with {:ok, found} <- read("memory_read", keys, %{"observations" => observations}) do
      {:ok, Map.put(found, "scopes", Map.new(scopes))}
    end
  end

  # --- turns ----------------------------------------------------------------------------

  # What of a turn event the server looks at.
  @heard ~w(type threadId runId provider model instanceId newConversation handedHistory
            tool itemType dropped waiting)

  # Runs in the plugin's feed, one event at a time; each call into the server is
  # synchronous, so `Host.await_feed/2` waiting on the feed has waited for the server too.
  # Every event reaches the server, which also tells from them whether events were lost
  # (`dropped/2`, and `follow/2` for a feed that went down or was replaced).
  @impl HalC2.Plugins.Extension
  def observe(event, _context) do
    {event, lineage} = event |> Map.take(@heard) |> lineage()

    case GenServer.call(__MODULE__, {:heard, event}) do
      {:judge, thread_id, what} ->
        GenServer.call(__MODULE__, {:judged, thread_id, judge(thread_id, lineage, what)})

      :ok ->
        :ok
    end
  end

  # A turn's start names the thread that delegated its thread, if one did: what that
  # thread took in reaches this one through what it asked. It names a fork's source too,
  # the runs that took a fork merged back (`"merged"`), and why the forks this run takes
  # count as outside content (`"brought"`). A conversation handed the thread's earlier one
  # goes on with it, though its provider starts a new one.
  defp lineage(%{"type" => "turn.started", "threadId" => thread_id} = event)
       when is_binary(thread_id) do
    event =
      if event["handedHistory"] == true, do: Map.put(event, "newConversation", false), else: event

    case Host.lineage(@id, thread_id) do
      {:ok, lineage} ->
        event =
          case lineage do
            %{"relationship" => "subagent", "parent" => parent} ->
              Map.put(event, "parent", parent)

            %{"relationship" => "fork", "parent" => source} ->
              Map.put(event, "fork", source)

            _ ->
              event
          end

        event = Map.put(event, "merged", Enum.map(lineage["merged"], & &1["runId"]))

        case merged(taken(lineage, [event["runId"]])) do
          {:tainted, reason} -> {Map.put(event, "brought", reason), lineage}
          :clean -> {event, lineage}
        end

      {:error, _} ->
        {event, nil}
    end
  end

  defp lineage(event), do: {event, nil}

  # What a thread took in that the server does not know of: `:all` of it, for a
  # conversation the plugin did not follow, or what the forks brought that these runs
  # took. A fork has its source's turns up to where it was taken, so its own history
  # shows what those called. Turns a rewind dropped are no longer in the conversation, nor
  # is a fork merged back that one of them took, but they may have reached the threads it
  # delegated or was merged back into before: `{:dropped, reason}` counts for those alone.
  defp judge(_thread_id, nil, _what), do: {:tainted, @untold}

  defp judge(thread_id, lineage, {:merged, runs}) do
    {dropped, kept} = lineage |> taken(runs) |> Enum.split_with(&(&1["dropped"] == true))

    with :clean <- merged(kept),
         {:tainted, reason} <- rewound(thread_id, dropped),
         do: {:dropped, reason}
  end

  defp judge(thread_id, lineage, :all) do
    with :clean <- from_history(thread_id),
         :clean <- if(lineage["imported"], do: {:tainted, @imported}, else: :clean),
         :clean <- carried(source(lineage, :all)),
         do: judge(thread_id, lineage, {:merged, Enum.map(lineage["merged"], & &1["runId"])})
  end

  # What a rewind took out of a thread, `merges` its dropped turns took included.
  defp rewound(thread_id, merges) do
    with :clean <- from_history(thread_id, dropped: true), do: merged(merges)
  end

  # The forks merged back into a thread that `runs` of it took.
  defp taken(lineage, runs), do: Enum.filter(lineage["merged"], &(&1["runId"] in runs))

  # What these forks merged back into a thread brought: all a fork ever took in, as
  # neither its summary nor its history says when it was merged.
  defp merged(merges) do
    case carried(for(m <- merges, do: {"merged", m["thread"], :all})) do
      {:tainted, @forked} -> {:tainted, @merged}
      {:tainted, _reason} -> {:tainted, @unmerged}
      :clean -> :clean
    end
  end

  # What a thread carries that its own turns do not show, from the threads whose
  # conversations reached it: each is `{how, thread, upto}`, the source of a fork taken at
  # run `upto`, a fork merged back, or a thread that delegated. Each leads on to those
  # that reached it in turn, a source's merge-backs only up to `upto`. A source the
  # plugin knows to be tainted by a call of its own is left to the turns the fork copied,
  # which tell one taken before the call from one taken after it.
  @reached_limit 64
  defp carried(reached, seen \\ %{})
  defp carried([], _seen), do: :clean

  defp carried(_reached, seen) when map_size(seen) == @reached_limit,
    do: {:tainted, @untold}

  defp carried([{how, thread_id, upto} | reached], seen) do
    # A run's ordinal sorts before `:all`.
    if Map.get(seen, {how, thread_id}, -1) >= upto do
      carried(reached, seen)
    else
      seen = Map.put(seen, {how, thread_id}, upto)

      with {:ok, lineage} <- Host.lineage(@id, thread_id),
           :unknown <- took_in(how, thread_id, lineage) do
        forks =
          for m <- lineage["merged"],
              (m["ordinal"] || 0) <= upto,
              do: {"merged", m["thread"], :all}

        carried(source(lineage, upto) ++ delegator(lineage) ++ forks ++ reached, seen)
      else
        {:error, _} -> {:tainted, @untold}
        :clean -> carried(reached, seen)
        tainted -> tainted
      end
    end
  end

  defp source(%{"relationship" => "fork", "parent" => source, "at" => at}, upto),
    do: [{"fork", source, min(at || :all, upto)}]

  defp source(_lineage, _upto), do: []

  defp delegator(%{"relationship" => "subagent", "parent" => parent}),
    do: [{"subagent", parent, :all}]

  defp delegator(_lineage), do: []

  defp took_in("fork", _thread_id, %{"here" => false}), do: {:tainted, @source_gone}

  defp took_in("fork", thread_id, _lineage),
    do: GenServer.call(__MODULE__, {:took_in, thread_id, "fork"})

  # What a fork did on another machine, or is doing now, may be anything.
  defp took_in("merged", _thread_id, %{"here" => here, "running" => running})
       when not here or running,
       do: {:tainted, @untold}

  # A thread the plugin does not follow is judged by its history, which has only ended
  # turns: one it is running may have called anything. Those it dropped by a rewind since
  # count too: nothing says whether it had them when it reached the other.
  defp took_in(_how, thread_id, lineage) do
    with :unknown <- GenServer.call(__MODULE__, {:took_in, thread_id, "subagent"}) do
      cond do
        not lineage["here"] or lineage["running"] -> {:tainted, @untold}
        lineage["imported"] or from_history(thread_id) != :clean -> {:tainted, @forked}
        from_history(thread_id, dropped: true) != :clean -> {:tainted, @forked}
        true -> :unknown
      end
    end
  end

  # How many ended turns a history page holds, and how many pages back the plugin reads.
  @history_page 50
  @history_pages 10

  # What a conversation the plugin joined late took in before: its ended turns, as far
  # back as the plugin reads. The history does not say where the conversation began, so
  # every turn the thread ran counts, and a thread with more than the plugin reads is
  # judged to have taken in outside content. A provider's subagent's calls are its own
  # thread's, out of reach here, so a turn one worked in counts as outside content too.
  # `dropped: true` judges the turns a rewind dropped instead (`Host.history/3`).
  defp from_history(thread_id, which \\ [], pages \\ @history_pages)

  defp from_history(_thread_id, _which, 0),
    do: {:tainted, "it ran more turns than the memory plugin reads back"}

  defp from_history(thread_id, which, pages) do
    case Host.history(@id, thread_id, [limit: @history_page] ++ which) do
      {:ok, turns} ->
        case Enum.find_value(turns, &outside/1) do
          nil when length(turns) < @history_page -> :clean
          nil -> from_history(thread_id, older(which, hd(turns)), pages - 1)
          reason -> {:tainted, reason}
        end

      {:error, _} ->
        {:tainted, "its earlier turns could not be read"}
    end
  end

  defp older(which, turn), do: Keyword.put(which, :before, turn["runId"])

  defp outside(turn) do
    tool = (turn["items"] || []) |> Enum.map(&called/1) |> Enum.find(&Guard.external?/1)

    cond do
      tool -> "it called #{tool}"
      turn["subagents"] == true -> "a subagent worked in it"
      true -> nil
    end
  end

  # --- agent tools ----------------------------------------------------------------------

  @impl HalC2.Plugins.Extension
  def agent_tools(%{thread_id: thread_id}) when is_binary(thread_id), do: tools()
  def agent_tools(_context), do: []

  @scope_read %{
    "type" => "string",
    "enum" => ["user", "project"],
    "description" => "Only the user's memory or only this project's; both when left out."
  }
  @scope_write %{
    "type" => "string",
    "enum" => ["user", "project"],
    "description" =>
      "project (the default): what holds for this repository. user: what holds for the user everywhere."
  }
  @strings %{"type" => "array", "items" => %{"type" => "string"}}
  @relation %{
    "type" => "object",
    "required" => ["from", "type", "to"],
    "properties" => %{
      "from" => %{"type" => "string"},
      "type" => %{"type" => "string", "description" => "In active voice: uses, owns, depends_on."},
      "to" => %{"type" => "string"}
    }
  }

  defp tools do
    limits = Graph.limits()

    [
      tool(
        "memory_search",
        "Search the memory agents share across threads and providers for entities whose name, type or observations hold every word of the query. Check it before work that may have been learned about before.",
        %{"query" => %{"type" => "string"}, "scope" => @scope_read},
        ["query"]
      ),
      tool(
        "memory_open",
        "Open entities of the shared memory by name: all their observations, with who wrote each and how far to trust it, and their relations.",
        %{"names" => @strings, "scope" => @scope_read},
        ["names"]
      ),
      tool(
        "memory_read",
        "An outline of the shared memory: entities, their types and relations, the most observed first, at most 200. observations: how many of each entity's newest observations to include (0 when left out).",
        %{
          "scope" => @scope_read,
          "observations" => %{"type" => "integer", "minimum" => 0, "maximum" => 20}
        },
        []
      ),
      tool(
        "memory_create",
        "Remember durable facts for later threads and other agents: create entities (a name, a type, observations) and relations between entities. An entity that exists gets the new observations. Keep each observation one short fact (at most #{limits.content} characters); never secrets.",
        %{
          "entities" => %{
            "type" => "array",
            "items" => %{
              "type" => "object",
              "required" => ["name"],
              "properties" => %{
                "name" => %{"type" => "string"},
                "type" => %{"type" => "string", "description" => "person, service, convention…"},
                "observations" => @strings
              }
            }
          },
          "relations" => %{"type" => "array", "items" => @relation},
          "scope" => @scope_write
        },
        []
      ),
      tool(
        "memory_add_observations",
        "Add facts to entities the shared memory has.",
        %{
          "observations" => %{
            "type" => "array",
            "items" => %{
              "type" => "object",
              "required" => ["entity", "contents"],
              "properties" => %{"entity" => %{"type" => "string"}, "contents" => @strings}
            }
          },
          "scope" => @scope_write
        },
        ["observations"]
      ),
      tool(
        "memory_delete",
        "Delete what has become wrong from the shared memory: entities by name (with their relations), observations by id, relations.",
        %{
          "entities" => @strings,
          "observations" => @strings,
          "relations" => %{"type" => "array", "items" => @relation},
          "scope" => @scope_write
        },
        []
      )
    ]
  end

  defp tool(name, description, properties, required) do
    schema = %{"type" => "object", "properties" => properties}
    schema = if required == [], do: schema, else: Map.put(schema, "required", required)
    %{"name" => name, "description" => description, "inputSchema" => schema}
  end

  @impl HalC2.Plugins.Extension
  def call_agent_tool(name, arguments, %{thread_id: thread_id})
      when name in @read_tools and is_binary(thread_id) and is_map(arguments) do
    with {:ok, scopes} <- read_scopes(thread_id, arguments["scope"]),
         keys = Enum.map(scopes, &elem(&1, 0)),
         {:ok, found} <- read(name, keys, arguments) do
      {:ok, Map.put(found, "scopes", Map.new(scopes))}
    end
  end

  def call_agent_tool(name, arguments, %{thread_id: thread_id})
      when is_map_key(@write_ops, name) and is_binary(thread_id) and is_map(arguments) do
    op = @write_ops[name]

    with {:ok, input, redactions} <- Graph.check(op, Map.drop(arguments, ["scope"])),
         {:ok, key, title} <- write_scope(thread_id, arguments["scope"]) do
      # What the thread did just before this call reaches the plugin first.
      fed = Host.await_feed(@id)
      by = %{"threadId" => thread_id, "threadTitle" => thread_title(thread_id)}

      with {:ok, answer} <-
             GenServer.call(__MODULE__, {:write, thread_id, fed, key, title, op, input, by}) do
        {:ok, redacted(answer, redactions)}
      end
    end
  end

  def call_agent_tool(name, _arguments, _context), do: {:error, "memory has no tool #{name}."}

  defp read("memory_search", keys, %{"query" => query}) when is_binary(query),
    do: GenServer.call(__MODULE__, {:read, &%{"entities" => Graph.search(&1, keys, query)}})

  defp read("memory_open", keys, %{"names" => names}) when is_list(names),
    do:
      GenServer.call(
        __MODULE__,
        {:read, &Graph.open(&1, keys, Enum.filter(names, fn name -> is_binary(name) end))}
      )

  defp read("memory_read", keys, arguments) do
    limit =
      case arguments["observations"] do
        n when is_integer(n) -> n |> max(0) |> min(20)
        _ -> 0
      end

    GenServer.call(__MODULE__, {:read, &Graph.read(&1, keys, limit)})
  end

  defp read(_name, _keys, _arguments), do: {:error, "Give a query, or names, as the tool asks."}

  defp redacted(answer, 0), do: answer

  defp redacted(answer, n),
    do:
      Map.put(
        answer,
        "redacted",
        "#{n} secret(s) were replaced by [redacted]; memory keeps none."
      )

  # `{key, title}` of each scope a thread reads: the user's, its project's, or both.
  defp read_scopes(_thread_id, "user"), do: {:ok, [{"user", "You"}]}

  defp read_scopes(thread_id, scope) do
    user = {"user", "You"}

    case {scope, project(thread_id)} do
      {"project", {:ok, key, title}} -> {:ok, [{key, title}]}
      {"project", {:error, message}} -> {:error, message}
      {_, {:ok, key, title}} -> {:ok, [user, {key, title}]}
      {_, {:error, _}} -> {:ok, [user]}
    end
  end

  defp write_scope(_thread_id, "user"), do: {:ok, "user", "You"}

  defp write_scope(thread_id, scope) when scope in [nil, "project"] do
    with {:ok, key, title} <- project(thread_id), do: {:ok, key, title}
  end

  defp write_scope(_thread_id, scope),
    do: {:error, "scope is user or project, not #{inspect(scope)}."}

  # The key and title of the memory of a thread's project, its git remote's where it
  # has one. Reading remotes runs git, so a project's key is kept a while.
  defp project(thread_id) do
    with {:ok, project_id} <- thread_project(thread_id), do: project_by_id(project_id)
  end

  defp project_by_id(project_id) do
    case GenServer.call(__MODULE__, {:project, project_id}) do
      {key, title} ->
        {:ok, key, title}

      nil ->
        {key, title} = project_key(project_id)
        GenServer.cast(__MODULE__, {:project, project_id, {key, title}})
        {:ok, key, title}
    end
  end

  defp thread_project(thread_id) do
    case Host.thread_project(@id, thread_id) do
      {:ok, project_id} -> {:ok, project_id}
      _ -> {:error, "This thread has no project memory; give scope user."}
    end
  end

  defp project_key(project_id) do
    remote =
      case Host.projects(@id) do
        {:ok, projects} -> Enum.find(projects, &(&1["id"] == project_id))
        _ -> nil
      end

    case remote do
      %{"repository" => repository} ->
        {Guard.project_key(remote, project_id), repository}

      nil ->
        {Guard.project_key(nil, project_id), project_title(project_id)}
    end
  end

  defp project_title(project_id) do
    with {:ok, rows} <- Host.threads(@id),
         %{"projectTitle" => title} when is_binary(title) <-
           Enum.find(rows, &(&1["projectId"] == project_id)) do
      title |> Guard.redact() |> elem(0)
    else
      _ -> project_id
    end
  end

  defp thread_title(thread_id) do
    case Host.thread(@id, thread_id) do
      {:ok, %{"title" => title}} when is_binary(title) -> title |> Guard.redact() |> elem(0)
      _ -> nil
    end
  end

  # --- server ---------------------------------------------------------------------------

  @impl GenServer
  def init(_settings) do
    state = %{
      graph: Graph.new(),
      held: nil,
      threads: %{},
      projects: %{},
      revision: 0,
      feed: nil,
      unsure: 0
    }

    {:ok, state |> load() |> publish()}
  end

  @impl GenServer
  def handle_call({:read, _fun}, _from, %{held: held} = state) when held != nil,
    do: {:reply, {:error, held_message(held)}, state}

  def handle_call({:read, fun}, _from, state), do: {:reply, {:ok, fun.(state.graph)}, state}

  def handle_call({:inspect_thread, _thread_id, _run_id, _fed}, _from, %{held: held} = state)
      when held != nil,
      do: {:reply, {:error, held_message(held)}, state}

  def handle_call({:inspect_thread, thread_id, run_id, fed}, _from, state) do
    state = feed_lost(state)
    thread = state.threads[thread_id]
    run = Enum.find((thread || %{})["runs"] || [], &(&1["runId"] == run_id))

    case review_reason(state, thread, fed) do
      nil when run == nil ->
        {:reply, {:skip, "the memory plugin has not followed this run's conversation"}, state}

      nil ->
        mark = %{"gen" => state.graph["gen"], "next" => state.graph["next"]}
        {:reply, {:ok, run |> Map.take(["provider", "model"]) |> Map.put("mark", mark)}, state}

      reason ->
        {:reply, {:skip, reason}, state}
    end
  end

  def handle_call({:flow_save, _, _, _, _, _, _}, _from, %{held: held} = state)
      when held != nil,
      do: {:reply, {:error, held_message(held)}, state}

  def handle_call({:flow_save, key, title, op, input, by, mark}, _from, state) do
    with :ok <- unforgotten(state.graph, key, mark),
         {:ok, graph, summary} <- Graph.apply_op(state.graph, key, title, op, input, by, now()) do
      durable(changed(state, graph), {:ok, summary}, "The memory is visible now but not durable.")
    else
      {:error, message} -> {:reply, {:error, message}, state}
    end
  end

  def handle_call({:write, _, _, _, _, _, _, _}, _from, %{held: held} = state) when held != nil,
    do: {:reply, {:error, held_message(held)}, state}

  def handle_call({:write, thread_id, fed, key, title, op, input, by}, _from, state) do
    state = feed_lost(state)
    thread = state.threads[thread_id]
    by = Map.merge(by, Map.take(thread || %{}, ["provider", "model"]))
    at = now()

    case review_reason(state, thread, fed) do
      nil ->
        by = Map.put(by, "tier", "agent")

        case Graph.apply_op(state.graph, key, title, op, input, by, at) do
          {:ok, graph, summary} -> {:reply, {:ok, summary}, changed(state, graph)}
          {:error, message} -> {:reply, {:error, message}, state}
        end

      reason ->
        by = Map.put(by, "tier", "untrusted-external")

        case Graph.propose(state.graph, key, title, op, input, by, reason, at) do
          {:ok, graph, id} ->
            answer = %{
              "pending" => id,
              "message" =>
                "Not stored yet: #{reason}, so this change waits for the user to approve it on the Memory page."
            }

            {:reply, {:ok, answer}, changed(state, graph)}

          {:error, message} ->
            {:reply, {:error, message}, state}
        end
    end
  end

  def handle_call({:user_write, _key, _op, _input}, _from, %{held: held} = state)
      when held != nil,
      do: {:reply, {:error, held_message(held)}, state}

  def handle_call({:user_write, key, op, input}, _from, state) do
    by = %{"tier" => "human-approved", "threadId" => nil, "provider" => nil, "model" => nil}

    # A scope another client forgot while this page had it open is gone, not made anew.
    with {:ok, title} <- user_scope(state.graph, key),
         {:ok, graph, summary} <- Graph.apply_op(state.graph, key, title, op, input, by, now()) do
      {:reply, {:ok, summary}, changed(state, graph)}
    else
      {:error, message} -> {:reply, {:error, message}, state}
    end
  end

  def handle_call({:scope, key}, _from, state) do
    case state.graph["scopes"][key] do
      nil when key == "user" -> {:reply, {:ok, scope_view("user", nil)}, state}
      nil -> {:reply, {:error, "There is no such memory."}, state}
      scope -> {:reply, {:ok, scope_view(key, scope)}, state}
    end
  end

  # Held memory is not this graph: changing it would save over the unreadable file.
  def handle_call(change, _from, %{held: held} = state)
      when held != nil and elem(change, 0) in [:approve, :reject, :edit, :forget],
      do: {:reply, {:error, held_message(held)}, state}

  def handle_call({:approve, id}, _from, state) do
    case Graph.approve(state.graph, id, now()) do
      {:ok, graph, summary} -> {:reply, {:ok, summary}, changed(state, graph)}
      {:error, message} -> {:reply, {:error, message}, state}
    end
  end

  def handle_call({:reject, id}, _from, state) do
    case Graph.reject(state.graph, id) do
      {:ok, graph} -> {:reply, {:ok, %{}}, changed(state, graph)}
      {:error, message} -> {:reply, {:error, message}, state}
    end
  end

  def handle_call({:edit, key, id, content}, _from, state) do
    case Graph.edit(state.graph, key, id, content, now()) do
      {:ok, graph} -> {:reply, {:ok, %{}}, changed(state, graph)}
      {:error, message} -> {:reply, {:error, message}, state}
    end
  end

  # What is forgotten stays so: a candidate a flow read before (`flow_save/6`) is refused
  # by the mark kept in `"forgotten"`, which the file keeps over a restart. A mark that
  # could not be written refuses it only until the MC stops, and the answer says so.
  def handle_call({:forget, key}, _from, state) do
    graph =
      state.graph
      |> update_in(["scopes"], &Map.delete(&1, key))
      |> update_in(["pending"], &Enum.reject(&1, fn proposal -> proposal["scope"] == key end))
      |> Graph.forgotten(key)

    durable(
      changed(state, graph),
      {:ok, %{}},
      "It is forgotten until the MC stops, but the forgetting is not durable."
    )
  end

  # Memory that is not held is what the file has, or newer: reading it again would drop
  # changes that could not be saved.
  def handle_call(:read_again, _from, %{held: nil} = state), do: {:reply, {:ok, %{}}, state}

  def handle_call(:read_again, _from, state) do
    state = load(%{state | held: nil})

    reply = if state.held, do: {:error, held_message(state.held)}, else: {:ok, %{}}
    {:reply, reply, publish(state)}
  end

  def handle_call(:start_afresh, _from, %{held: nil} = state), do: {:reply, {:ok, %{}}, state}

  def handle_call(:start_afresh, _from, state) do
    with {:ok, path} <- path() do
      aside = aside(path, System.os_time(:second), 0)

      case File.rename(path, aside) do
        result when result == :ok or result == {:error, :enoent} ->
          # The unreadable file's proposals and observations may still be on a page, or
          # read again from the kept file: a new graph's ids never repeat them. What it
          # forgot is not known, so a flow's change read before is refused (`unforgotten/3`).
          graph = Map.put(Graph.new(), "afresh", true)

          durable(
            changed(%{state | held: nil}, graph),
            {:ok, %{"keptAs" => Path.basename(aside)}},
            "Memory started afresh until the MC stops, but not durably."
          )

        {:error, reason} ->
          {:reply, {:error, "#{@file_name} could not be moved aside: #{reason}"}, state}
      end
    else
      {:error, message} -> {:reply, {:error, message}, state}
    end
  end

  # A thread that started a new conversation was judged for its children only: its own
  # writes start afresh, but what it took in before reached the threads it delegated,
  # those the plugin hears of later too, as it cannot tell when they were delegated.
  def handle_call({:judged, thread_id, judged}, _from, state) do
    thread = state.threads[thread_id] || %{}
    earlier? = thread["history"] == "judging"
    thread = Map.drop(thread, ["status", "history"])

    case judged do
      {:tainted, reason} when earlier? ->
        state = put_thread(state, thread_id, put_passed(thread, thread["passed"], reason))
        {:reply, :ok, pass_on(state, thread_id)}

      {:tainted, reason} ->
        {:reply, :ok, state |> put_thread(thread_id, thread) |> taint(thread_id, reason)}

      {:dropped, reason} ->
        state = put_thread(state, thread_id, Map.put(thread, "dropped", reason))
        {:reply, :ok, pass_on(state, thread_id)}

      :clean ->
        {:reply, :ok, put_thread(state, thread_id, thread)}
    end
  end

  # What the plugin knows of a thread that reached another (`carried/2`), `:unknown` when
  # that does not settle it. The feed asks, which may be a new one the server has not
  # heard yet.
  def handle_call({:took_in, thread_id, how}, {feed, _tag}, state) do
    state = follow(state, feed)
    {:reply, known(state, thread_id, how), state}
  end

  # A turn event, from the feed that delivers it. `{:judge, thread_id, what}` asks the
  # feed to read what the thread took in before (`judge/3`) and answer `{:judged, ...}`.
  def handle_call({:heard, event}, {feed, _tag}, state) do
    state = state |> follow(feed) |> dropped(event)
    {reply, state} = heard(event, state)
    {:reply, reply, %{state | unsure: max(state.unsure - 1, 0)}}
  end

  def handle_call({:project, project_id}, _from, state) do
    reply =
      case state.projects[project_id] do
        {value, at} -> if System.monotonic_time(:millisecond) - at < @project_ttl_ms, do: value
        nil -> nil
      end

    {:reply, reply, state}
  end

  # The feed went down with whatever events it still held, and those sent until the next
  # one starts are lost. The next feed hears only what was sent after it started.
  @impl GenServer
  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{feed: {_, ref}} = state),
    do: {:noreply, %{missed(state) | feed: nil, unsure: 0}}

  def handle_info(_message, state), do: {:noreply, state}

  @impl GenServer
  def handle_cast({:project, project_id, value}, state),
    do:
      {:noreply, put_in(state.projects[project_id], {value, System.monotonic_time(:millisecond)})}

  defp user_scope(_graph, "user"), do: {:ok, "You"}

  defp user_scope(graph, key) do
    case graph["scopes"][key] do
      %{"title" => title} -> {:ok, title}
      nil -> {:error, "There is no such memory."}
    end
  end

  defp put_thread(state, thread_id, thread), do: put_in(state.threads[thread_id], thread)

  # The runs of the conversation a thread's record follows, newest first, each with the
  # provider and model it ran on: `memory.extract` ties a finished run to the record by
  # them (`inspect_thread/2`).
  @runs_kept 20
  @forgotten "That memory was forgotten after this change was proposed, so it is not saved."
  @set_aside "Memory was started afresh after this change was proposed, so it is not saved."

  defp put_run(thread, %{"runId" => run_id} = event, earlier) when is_binary(run_id) do
    run = %{"runId" => run_id, "provider" => event["provider"], "model" => event["model"]}
    Map.put(thread, "runs", Enum.take([run | earlier], @runs_kept))
  end

  defp put_run(thread, _event, _earlier), do: Map.put(thread, "runs", [])

  # Whether a change read with `mark` may still go to scope `key`: not once it was
  # forgotten after the mark. Marks count only within one memory. Memory started afresh
  # (`"afresh"`) does not know what the memory it set aside forgot, so it refuses every
  # change read from another. A memory never written before a restart has a new `gen`
  # too, with nothing forgotten: any forgetting of the scope is after the mark.
  defp unforgotten(graph, key, %{"gen" => gen, "next" => next}) do
    at = graph["forgotten"][key]

    cond do
      gen == graph["gen"] and (at == nil or (is_integer(next) and next > at)) -> :ok
      gen == graph["gen"] -> {:error, @forgotten}
      graph["afresh"] == true -> {:error, @set_aside}
      at == nil -> :ok
      true -> {:error, @forgotten}
    end
  end

  defp unforgotten(_graph, _key, _mark), do: :ok

  defp heard(%{"type" => "turn.started", "threadId" => thread_id} = event, state)
       when is_binary(thread_id) do
    merged = event["merged"] || []

    by =
      event
      |> Map.take(["parent", "fork"])
      |> Map.merge(%{"provider" => event["provider"], "model" => event["model"]})
      |> Map.merge(%{"instance" => event["instanceId"], "merged" => merged})

    known = state.threads[thread_id]
    was = known || %{}
    # A start that may have been sent before events the feed missed is followed by
    # events the plugin never heard, of this thread too. A thread delegated by one that
    # took in outside content was asked to work on it, whichever conversation it is in.
    unsure = if state.unsure > 0, do: @missed
    inherited = was["inherited"] || inherited(state, by["parent"])
    by = if inherited, do: Map.put(by, "inherited", inherited), else: by
    by = if unsure, do: Map.put(by, "missed", true), else: by
    # A conversation handed the thread's earlier ones holds what those took in. So may
    # one another provider goes on with: the thread left it for the one followed since.
    again? =
      event["newConversation"] != true and
        (event["handedHistory"] == true or other_provider?(was, by))

    taint = unsure || inherited || event["brought"] || if(again?, do: was["passed"])
    # The merge-backs the thread took in turns the plugin did not hear, or that an older
    # version of it kept nothing of, nor of turns a rewind dropped.
    unheard = (merged -- (was["merged"] || [])) -- [event["runId"]]
    unheard? = unheard != [] or not is_map_key(was, "merged")

    cond do
      event["newConversation"] == true ->
        kept = if unsure, do: was["taint"]

        thread =
          was
          |> Map.take(@lasting)
          |> Map.merge(by)
          |> Map.put("taint", kept)
          |> put_passed(was["passed"], was["taint"])
          |> put_run(event, [])

        # Its earlier conversation, as far as the plugin does not know it, may have
        # reached the threads it delegated: they wait until it is judged.
        what =
          cond do
            unjudged?(known) or was["fork"] != by["fork"] -> :all
            unheard? -> {:merged, unheard}
            true -> nil
          end

        thread = if what, do: Map.put(thread, "history", "judging"), else: thread
        state = state |> put_thread(thread_id, thread) |> taint(thread_id, taint)
        {if(what, do: {:judge, thread_id, what}, else: :ok), state}

      # A fork followed without its source being known (by an older version of the plugin,
      # or from a call heard before its start) is judged by it once.
      known == nil or was["status"] == "judging" or was["fork"] != by["fork"] or again? ->
        was = if was["status"] == "judging", do: Map.take(was, @lasting), else: was
        judging(state, thread_id, was, by, event, taint, :all)

      unheard? ->
        judging(state, thread_id, was, by, event, taint, {:merged, unheard})

      true ->
        thread = was |> Map.merge(by) |> Map.delete("status") |> put_run(event, was["runs"] || [])
        {:ok, state |> put_thread(thread_id, thread) |> taint(thread_id, taint)}
    end
  end

  defp heard(%{"type" => "turn.item", "threadId" => thread_id} = item, state)
       when is_binary(thread_id) do
    tool = called(item)

    if Guard.external?(tool),
      do: {:ok, taint(state, thread_id, "it called #{tool}")},
      else: {:ok, state}
  end

  defp heard(_event, state), do: {:ok, state}

  # The conversation a thread goes on in, waiting until what of it the plugin does not
  # know is judged.
  defp judging(state, thread_id, was, by, event, taint, what) do
    thread =
      was
      |> Map.merge(by)
      |> Map.delete("history")
      |> Map.put("status", "judging")
      |> Map.put_new("taint", nil)
      |> put_run(event, was["runs"] || [])

    {{:judge, thread_id, what}, state |> put_thread(thread_id, thread) |> taint(thread_id, taint)}
  end

  # An older version of the plugin kept the provider alone.
  defp other_provider?(was, by),
    do: Enum.any?(["instance", "provider"], &(was[&1] != nil and by[&1] not in [nil, was[&1]]))

  # The tool an item called. A provider's own web search or fetch (Codex's `webSearch`,
  # an ACP `fetch`) may come without a name; its item says what it is.
  defp called(%{"tool" => tool}) when is_binary(tool), do: tool
  defp called(%{"itemType" => "web_search"}), do: "web_search"
  defp called(_item), do: nil

  # Marks a thread as having taken in outside content for `reason`, unless it already
  # has, and with it every thread it delegated that the plugin follows (`pass_on/2`).
  defp taint(state, _thread_id, nil), do: state

  defp taint(state, thread_id, reason) do
    thread = state.threads[thread_id] || %{"status" => "unfollowed"}

    if is_binary(thread["taint"]),
      do: state,
      else: state |> put_thread(thread_id, Map.put(thread, "taint", reason)) |> pass_on(thread_id)
  end

  # Every thread `thread_id` delegated that the plugin follows, and theirs, took in what
  # it did: a child still running works on what its parent now asks of it, and a child
  # that ended writes nothing more. A new conversation of the child's does not undo
  # what it was asked to work on, so it keeps it while the plugin knows the thread.
  defp pass_on(state, thread_id) do
    for {child, %{"parent" => ^thread_id}} <- state.threads, reduce: state do
      state ->
        case state.threads[child] do
          %{"inherited" => _} ->
            state

          thread ->
            state
            |> put_thread(child, Map.put(thread, "inherited", @delegated))
            |> taint(child, @delegated)
            |> pass_on(child)
        end
    end
  end

  # What a thread delegated by `parent` starts with: tainted if its parent is, or was in
  # a conversation before the one it is in now, or by turns it dropped since.
  defp inherited(state, parent) when is_binary(parent) do
    parent = state.threads[parent] || %{}
    if Enum.any?(~w(taint passed dropped), &is_binary(parent[&1])), do: @delegated
  end

  defp inherited(_state, _parent), do: nil

  # What the thread's earlier conversations took in, its new one notwithstanding: it
  # reached the threads they delegated, and is back once a conversation is handed them.
  # One that no turn shows is kept before `reason`, one that a turn does.
  defp put_passed(thread, passed, reason) do
    passed = if passed in @unshown, do: passed, else: reason || passed
    if passed, do: Map.put(thread, "passed", passed), else: thread
  end

  # What the server knows of a thread that reached another: as a fork's source, only
  # what the turns the fork copied do not show. Events missed of a thread that was tainted
  # by a call already are not the reason it gives, but may be from before that call.
  defp known(state, thread_id, "fork") do
    thread = state.threads[thread_id] || %{}

    if is_binary(thread["inherited"]) or thread["missed"] == true or
         thread["taint"] in @unshown or thread["passed"] in @unshown,
       do: {:tainted, @forked},
       else: :unknown
  end

  defp known(state, thread_id, _how) do
    cond do
      inherited(state, thread_id) -> {:tainted, @forked}
      unfollowed_parent?(state, %{"parent" => thread_id}) -> :unknown
      true -> :clean
    end
  end

  # Whether what a thread took in before its new conversation is unknown to the plugin.
  defp unjudged?(nil), do: true
  defp unjudged?(%{"status" => status}) when status in ["judging", "unfollowed"], do: true
  defp unjudged?(%{"history" => "judging"}), do: true
  defp unjudged?(_thread), do: false

  # Whether a thread was delegated, directly or further up, by one the plugin does not
  # follow (it was off or restarted since, or has not judged it yet, or an older version
  # of it did, which kept no `"merged"`): what that thread
  # took in is unknown, so its children's writes wait until it is judged.
  defp unfollowed_parent?(state, thread, depth \\ 32)
  defp unfollowed_parent?(_state, _thread, 0), do: true

  defp unfollowed_parent?(state, %{"parent" => parent}, depth) when is_binary(parent) do
    case state.threads[parent] do
      nil -> true
      %{"status" => status} when status in ["judging", "unfollowed"] -> true
      %{"history" => "judging"} -> true
      thread when not is_map_key(thread, "merged") -> true
      thread -> unfollowed_parent?(state, thread, depth - 1)
    end
  end

  defp unfollowed_parent?(_state, _thread, _depth), do: false

  # The feed tells the next event it delivers how many it dropped, and how many were
  # still waiting behind that one (`HalC2.Plugins.Feed`): those, and it, may have been
  # sent before the dropped ones.
  defp dropped(state, %{"dropped" => n} = event) when is_integer(n) and n > 0 do
    waiting = if is_integer(event["waiting"]), do: event["waiting"], else: 0
    %{missed(state) | unsure: max(state.unsure, waiting + 1)}
  end

  defp dropped(state, _event), do: state

  # The feed delivering events. One that is not the feed the plugin heard before
  # replaced a feed that went down: what the old one held, and what was sent while
  # there was none, is lost. A new feed hears only what was sent after it started.
  defp follow(%{feed: {feed, _}} = state, feed), do: state

  defp follow(state, feed) do
    state =
      case state.feed do
        nil ->
          state

        {_old, ref} ->
          Process.demonitor(ref, [:flush])
          %{missed(state) | unsure: 0}
      end

    %{state | feed: {feed, Process.monitor(feed)}}
  end

  # A feed that went down without the plugin hearing of it yet.
  defp feed_lost(%{feed: {feed, ref}} = state) do
    if Process.alive?(feed) do
      state
    else
      Process.demonitor(ref, [:flush])
      %{missed(state) | feed: nil, unsure: 0}
    end
  end

  defp feed_lost(state), do: state

  # Every thread the plugin follows may have done what it did not hear, one tainted for
  # another reason too, which that reason would hide.
  defp missed(state) do
    threads =
      Map.new(state.threads, fn {id, thread} ->
        thread = Map.put(thread, "missed", true)
        {id, Map.update(thread, "taint", @missed, &(&1 || @missed))}
      end)

    %{state | threads: threads}
  end

  # Why a write from a thread waits for the user, or nil when it need not.
  defp review_reason(_state, _thread, :busy),
    do: "the memory plugin has not caught up with what agents did"

  defp review_reason(_state, nil, _fed),
    do: "the memory plugin has not followed this thread's turn"

  defp review_reason(_state, %{"status" => status}, _fed)
       when status in ["judging", "unfollowed"],
       do: "the memory plugin has not followed this thread's turn"

  defp review_reason(_state, %{"taint" => taint}, _fed) when is_binary(taint),
    do: "this conversation took in outside content (#{taint})"

  defp review_reason(state, thread, _fed) do
    if unfollowed_parent?(state, thread),
      do: "the memory plugin has not followed the thread that delegated this one"
  end

  defp held_message(held),
    do: "Memory is held: #{held} The user can read it again or start afresh on the Memory page."

  # --- keeping it ------------------------------------------------------------------------

  defp path do
    {:ok, Path.join(Host.data_dir(@id), @file_name)}
  rescue
    error in File.Error ->
      {:error, "#{@file_name}'s folder could not be made (#{:file.format_error(error.reason)})."}
  end

  # A name beside `path` for the unreadable file that no file set aside before has.
  defp aside(path, at, n) do
    name = if n == 0, do: "#{path}.unreadable-#{at}", else: "#{path}.unreadable-#{at}-#{n}"
    if File.exists?(name), do: aside(path, at, n + 1), else: name
  end

  defp load(state) do
    with {:ok, path} <- path(),
         {:ok, text} <- read_file(path) do
      case JSON.decode(text) do
        {:ok, graph} ->
          if Graph.valid?(graph),
            do: %{state | graph: Graph.with_gen(graph)},
            else: hold(state, "#{@file_name} is not memory this plugin can read.")

        _ ->
          hold(state, "#{@file_name} is not memory this plugin can read.")
      end
    else
      :none -> %{state | graph: Graph.new()}
      {:error, message} -> hold(state, message)
    end
  end

  defp read_file(path) do
    case File.read(path) do
      {:ok, text} -> {:ok, text}
      {:error, :enoent} -> :none
      {:error, reason} -> {:error, "#{@file_name} could not be read (#{reason})."}
    end
  end

  defp hold(state, message) do
    Logger.warning("memory is held: #{message}")
    %{state | held: message, graph: Graph.new()}
  end

  # Saves the graph and tells the page. A graph that cannot be saved is still kept in
  # memory, and the page says so.
  defp changed(state, graph) do
    state = %{state | graph: graph}

    saved =
      with {:ok, file} <- path(),
           tmp = file <> ".tmp",
           :ok <- File.write(tmp, JSON.encode!(graph)),
           do: File.rename(tmp, file)

    state =
      case saved do
        :ok ->
          Map.delete(state, :unsaved)

        {:error, reason} ->
          Logger.warning("memory could not be saved: #{inspect(reason)}")

          Map.put(
            state,
            :unsaved,
            "Memory could not be saved (#{reason}); changes last until the MC stops."
          )
      end

    publish(state)
  end

  # The reply to a change kept in memory: `ok` once it is on disk, else an error saying
  # what could not be saved and `not_durable`, what that leaves of the change.
  defp durable(state, ok, not_durable) do
    case Map.get(state, :unsaved) do
      nil -> {:reply, ok, state}
      unsaved -> {:reply, {:error, "#{unsaved} #{not_durable}"}, state}
    end
  end

  defp publish(state) do
    state = %{state | revision: state.revision + 1}
    Host.publish(@id, @topic, summary(state))
    state
  end

  @doc false
  # What the page shows without opening a scope: each scope's size, and the proposals
  # waiting with what each would change.
  def summary(state) do
    scopes =
      for {key, scope} <- Map.put_new(state.graph["scopes"], "user", nil) do
        scope = scope || %{"title" => "You", "entities" => %{}, "relations" => []}

        %{
          "key" => key,
          "title" => scope["title"] || key,
          "kind" => kind(key),
          "entities" => map_size(scope["entities"]),
          "observations" =>
            scope["entities"]
            |> Map.values()
            |> Enum.map(&length(&1["observations"]))
            |> Enum.sum(),
          "relations" => length(scope["relations"])
        }
      end
      |> Enum.sort_by(&{&1["key"] != "user", String.downcase(&1["title"])})

    %{
      "revision" => state.revision,
      "scopes" => scopes,
      "pending" => state.graph["pending"],
      "held" => state.held,
      "unsaved" => Map.get(state, :unsaved)
    }
  end

  defp kind("user"), do: "user"
  defp kind("git:" <> _), do: "repository"
  defp kind(_key), do: "project"

  defp scope_view(key, nil),
    do: %{"key" => key, "title" => "You", "entities" => [], "relations" => []}

  defp scope_view(key, scope) do
    %{
      "key" => key,
      "title" => scope["title"] || key,
      "entities" =>
        scope["entities"] |> Map.values() |> Enum.sort_by(&String.downcase(&1["name"])),
      "relations" => scope["relations"]
    }
  end

  defp now, do: DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()
end

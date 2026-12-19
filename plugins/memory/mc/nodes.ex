defmodule HalC2Plugins.Memory.Nodes.Extract do
  @moduledoc """
  The `memory.extract` flow node: reads a finished turn's text and metadata, checks
  the plugin's synchronous taint guard for the thread, extracts durable candidate
  entities and observations, redacts secrets through `HalC2Plugins.Memory.Graph.check/2`,
  and emits a `candidate` payload for the core `proposal` node.

  Turns that did not complete, have no extractable candidates, or came from a thread
  the memory plugin has not cleanly followed (or that took in outside content), or whose
  thread has no project when the scope is project, are skipped on the `skipped` branch
  without emitting `candidate`, so downstream `proposal` and `memory.save` nodes are
  skipped cleanly. So is a turn whose run the plugin cannot tie to the conversation it
  followed (`HalC2Plugins.Memory.inspect_thread/2`): another run may have started since.

  With no Text wired and no text in the event, it reads the run's answer itself
  (`HalC2Plugins.Memory.turn_answer/2`), so a flow need not keep the raw turn text
  among its run's outputs (`trigger.turn`'s `includeText`).

  What the proposal shows and what approving it saves are the same: the summary stays
  within what a proposal shows (`@shown_bytes`), and the observations that do not fit
  are left out of the candidate too.
  """

  alias HalC2Plugins.Memory
  alias HalC2Plugins.Memory.{Graph, Guard}

  @max_items 50

  # What the core `proposal` node shows of its text (`HalC2.Flows.Nodes.Proposal`).
  @shown_bytes 2 * 1024

  @scopes [
    %{"value" => "project", "label" => "Project"},
    %{"value" => "user", "label" => "User"}
  ]

  @inline_marker ~r/^\s*(?:[-*•]\s+|\d+\.\s+)?(?:\*\*)?(remember|memory|decision|convention|fact)(?::\*\*|\*\*:|:)\s*(.+)$/iu
  @section_heading ~r/^\s*(?:\#{1,6}\s+|\*\*)(remember|memories|memory|decisions|decision|conventions|convention|facts|fact)(?:\*\*)?:?\s*$/iu
  @any_heading ~r/^\s*\#{1,6}\s+\S/
  @bullet_item ~r/^\s*(?:[-*•]\s+|\d+\.\s+)(.+)$/u
  @entity_split ~r/\A([^:\n]{1,80}?):\s+(.+)\z/u
  @typed_entity ~r/\A(.+?)\s*\(([^()]{1,40})\)\z/u

  def spec do
    %{
      "type" => "extract",
      "label" => "Extract memories",
      "description" =>
        "Extracts candidate entities and observations from a finished turn, redacting secrets and skipping tainted, unfollowed or empty turns.",
      "category" => "transform",
      "role" => "step",
      "pluginId" => nil,
      "inputs" => [
        %{"id" => "thread", "label" => "Thread", "type" => "thread", "optional" => true},
        %{"id" => "text", "label" => "Text", "type" => "text", "optional" => true},
        %{"id" => "status", "label" => "Status", "type" => "text", "optional" => true},
        %{"id" => "event", "label" => "Event", "type" => "event", "optional" => true}
      ],
      "outputs" => [
        %{"id" => "candidate", "label" => "Candidate", "type" => "json"},
        %{"id" => "skipped", "label" => "Skipped", "type" => "json"}
      ],
      "config" => [
        %{
          "key" => "scope",
          "label" => "Scope",
          "type" => "choice",
          "options" => @scopes,
          "default" => "project",
          "description" =>
            "Where extracted memories go: the thread's project or the user's memory."
        },
        %{
          "key" => "entityType",
          "label" => "Default entity type",
          "type" => "text",
          "default" => "note",
          "description" => "Entity type when an extracted line does not specify one."
        }
      ],
      "permissions" => ["turns:observe", "projects:read", "threads:read"]
    }
  end

  def branches?, do: true

  def run(inputs, config, _ctx) do
    event = if is_map(inputs["event"]), do: inputs["event"], else: %{}
    thread = if is_map(inputs["thread"]), do: inputs["thread"], else: %{}
    thread_id = non_blank(thread["threadId"]) || non_blank(event["threadId"])
    run_id = non_blank(event["runId"]) || non_blank(thread["runId"])
    project_id = non_blank(thread["projectId"]) || non_blank(event["projectId"])
    status = non_blank(inputs["status"]) || non_blank(event["status"])

    cond do
      status != nil and status != "completed" ->
        skip("turn ended with status #{status}")

      run_id == nil ->
        skip("turn names no run")

      true ->
        case turn_text(inputs["text"] || event["text"], thread_id, run_id) do
          {:ok, text} when is_binary(text) ->
            if String.trim(text) == "",
              do: skip("turn has no text"),
              else: extract_for_thread(thread_id, run_id, project_id, thread, event, text, config)

          {:ok, _} ->
            skip("turn has no text")

          # The thread was deleted or moved to another MC after its turn ended.
          {:error, {why, message}} when why in [:gone, :away] ->
            skip(message)

          {:error, message} ->
            {:error, message}
        end
    end
  end

  # A turn's text is its answer, read now unless the event carries it. Either way the
  # thread is asked: one deleted or moved away since its turn ended is skipped.
  defp turn_text(text, thread_id, run_id) when is_binary(thread_id) do
    with {:ok, answer} <- Memory.turn_answer(thread_id, run_id), do: {:ok, text || answer}
  end

  defp turn_text(text, _thread_id, _run_id), do: {:ok, text}

  defp extract_for_thread(thread_id, run_id, project_id, thread, event, text, config) do
    case Memory.inspect_thread(thread_id, run_id) do
      {:skip, reason} ->
        skip(reason)

      {:error, message} ->
        {:error, message}

      {:ok, agent_info} ->
        thread_title = Memory.thread_title_for(thread_id, thread["title"] || event["threadTitle"])
        default_entity = thread_title || "general"
        default_type = non_blank(config["entityType"]) || "note"

        case extract(text, default_entity, default_type) do
          {[], _redacted} ->
            skip("no candidate memories found in turn")

          {entities, redacted} ->
            build_candidate(
              entities,
              redacted,
              config["scope"],
              {project_id, thread_id, thread_title},
              agent_info
            )
        end
    end
  end

  defp build_candidate(entities, redacted, scope, {project_id, thread_id, thread_title}, info) do
    with {:ok, checked, redactions} <-
           Graph.check("create", %{"entities" => entities, "relations" => []}),
         {:ok, scope_key, scope_title} <- candidate_scope(scope, project_id, thread_id),
         redactions = redactions + redacted,
         {:ok, shown, summary} <-
           fit_summary(scope_title, thread_title, checked["entities"], redactions) do
      by = %{
        "threadId" => thread_id,
        "threadTitle" => thread_title,
        "provider" => info["provider"],
        "model" => info["model"]
      }

      {:ok,
       %{
         "candidate" => %{
           "scope" => scope_key,
           "scopeTitle" => scope_title,
           "projectId" => project_id,
           "op" => "create",
           "input" => %{checked | "entities" => shown},
           "by" => by,
           "mark" => info["mark"],
           "redactions" => redactions,
           "summary" => summary
         }
       }}
    else
      {:skip, reason} -> skip(reason)
      error -> error
    end
  end

  # A turn whose thread has no project has no project memory to propose to: that skips,
  # as an empty or tainted turn does, rather than failing the run. A scope that is not
  # user or project is still the node's error.
  defp candidate_scope(scope, project_id, thread_id) when scope in [nil, "", "project"] do
    case Memory.resolve_scope(scope, project_id, thread_id) do
      {:ok, key, title} -> {:ok, key, title}
      {:error, _} -> {:skip, "turn's thread has no project memory; set scope to user to keep it"}
    end
  end

  defp candidate_scope(scope, project_id, thread_id),
    do: Memory.resolve_scope(scope, project_id, thread_id)

  @doc """
  Extracts candidate entities and observations from turn `text` using explicit memory
  markers (`Remember:`, `Memory:`, `Decision:`, `Convention:`, `Fact:`) and matching
  markdown sections (`## Remember`, `## Decisions`, `## Conventions`, `## Facts`,
  `## Memories`). Returns a list of `%{"name", "type", "observations"}` maps in
  appearance order, merged by entity name and deduplicated.
  """
  def extract_entities(text, default_entity \\ "general", default_type \\ "note"),
    do: text |> extract(default_entity, default_type) |> elem(0)

  # The entities, with how many secrets were redacted from the observations kept. Each
  # marked line is redacted whole, before it is split into an entity and what it says:
  # `password=hunter2` split at its `=` would leave `hunter2` a bare value no pattern of
  # `HalC2Plugins.Memory.Guard` knows for a secret.
  defp extract(text, default_entity, default_type) when is_binary(text) do
    fallback_entity =
      case non_blank(default_entity) do
        nil -> "general"
        name -> name |> Guard.redact() |> elem(0)
      end

    fallback_type = non_blank(default_type) || "note"

    {items, _section} =
      text
      |> String.split(~r/\r?\n/)
      |> Enum.reduce({[], nil}, fn line, {acc, section} ->
        parse_line(line, acc, section, fallback_entity, fallback_type)
      end)

    items
    |> Enum.reverse()
    |> merge_entities()
  end

  defp extract(_text, _default_entity, _default_type), do: {[], 0}

  defp parse_line(line, acc, section, default_entity, default_type) do
    cond do
      match = Regex.run(@inline_marker, line) ->
        [_, marker, body] = match
        type = marker_type(marker, default_type)
        {append_item(acc, body, default_entity, type), section}

      match = Regex.run(@section_heading, line) ->
        [_, heading] = match
        {acc, marker_type(heading, default_type)}

      Regex.match?(@any_heading, line) ->
        {acc, nil}

      section != nil and Regex.match?(@bullet_item, line) ->
        [_, body] = Regex.run(@bullet_item, line)
        {append_item(acc, body, default_entity, section), section}

      String.trim(line) == "" ->
        {acc, section}

      true ->
        {acc, nil}
    end
  end

  defp append_item(acc, body, default_entity, marker_type) do
    case parse_entry(body, default_entity, marker_type) do
      nil -> acc
      entry -> [entry | acc]
    end
  end

  defp parse_entry(body, default_entity, marker_type) do
    {body, redacted} = body |> String.trim() |> Guard.redact()

    if body == "" do
      nil
    else
      case Regex.run(@entity_split, body) do
        [_, left, obs] ->
          if entity_prefix?(left) do
            {name, type} = split_entity_type(left, marker_type)
            build_entry(name, type, obs, redacted)
          else
            build_entry(default_entity, marker_type, body, redacted)
          end

        nil ->
          build_entry(default_entity, marker_type, body, redacted)
      end
    end
  end

  defp entity_prefix?(left) do
    trimmed = String.trim(left)
    words = String.split(trimmed)

    trimmed != "" and
      not String.contains?(trimmed, [".", "!", "?"]) and
      length(words) <= 6
  end

  defp split_entity_type(left, fallback_type) do
    trimmed = String.trim(left)

    case Regex.run(@typed_entity, trimmed) do
      [_, name, type] -> {String.trim(name), String.trim(type)}
      nil -> {trimmed, fallback_type}
    end
  end

  defp build_entry(name, type, obs, redacted) do
    name = String.trim(name)
    type = String.trim(type)
    obs = String.trim(obs)

    if name != "" and type != "" and obs != "", do: {name, type, obs, redacted}
  end

  defp merge_entities(entries) do
    {order, by_name, redacted} =
      Enum.reduce(entries, {[], %{}, 0}, fn {name, type, obs, n}, {order, by_name, redacted} ->
        case Map.get(by_name, name) do
          nil ->
            if length(order) >= @max_items do
              {order, by_name, redacted}
            else
              entity = %{"name" => name, "type" => type, "observations" => [obs]}
              {[name | order], Map.put(by_name, name, entity), redacted + n}
            end

          entity ->
            observations = entity["observations"]

            if obs in observations or length(observations) >= @max_items do
              {order, by_name, redacted}
            else
              updated = Map.put(entity, "observations", observations ++ [obs])
              {order, Map.put(by_name, name, updated), redacted + n}
            end
        end
      end)

    entities =
      order
      |> Enum.reverse()
      |> Enum.map(&Map.fetch!(by_name, &1))

    {entities, redacted}
  end

  defp marker_type(marker, default_type) do
    case String.downcase(marker) do
      m when m in ["decision", "decisions"] -> "decision"
      m when m in ["convention", "conventions"] -> "convention"
      m when m in ["fact", "facts"] -> "fact"
      _ -> default_type
    end
  end

  # The entities whose observations the summary shows, and the summary, within what a
  # proposal shows: an observation that does not fit is left out of both, so approving
  # saves only what the person read. Nothing fitting skips the turn.
  defp fit_summary(scope_title, thread_title, entities, redactions) do
    header =
      if is_binary(thread_title) and thread_title != "",
        do: "Remember in #{scope_title} (from #{thread_title}):",
        else: "Remember in #{scope_title}:"

    footer = if redactions > 0, do: ["(#{redactions} secret(s) redacted)"], else: []
    lines = for entity <- entities, obs <- entity["observations"], do: {entity, obs}
    # Room for the footers, the most a left-out note could take included.
    room = @shown_bytes - byte_size(Enum.join([header | footer], "\n")) - 64

    {kept, _room} =
      Enum.reduce(lines, {[], room}, fn {entity, obs}, {kept, room} ->
        line = "- #{entity["name"]} (#{entity["type"]}): #{obs}"
        size = byte_size(line) + 1

        if size <= room, do: {[{entity, obs, line} | kept], room - size}, else: {kept, room}
      end)

    kept = Enum.reverse(kept)
    left_out = length(lines) - length(kept)

    if kept == [] do
      {:skip, "the candidate memories are too long to show in a proposal"}
    else
      shown =
        for entity <- entities,
            observations = for({^entity, obs, _} <- kept, do: obs),
            observations != [],
            do: %{entity | "observations" => observations}

      note = if left_out > 0, do: ["(#{left_out} more left out: too long to show)"], else: []
      summary = Enum.join([header | Enum.map(kept, &elem(&1, 2))] ++ note ++ footer, "\n")
      {:ok, shown, summary}
    end
  end

  defp skip(reason), do: {:ok, %{"skipped" => %{"reason" => reason}}}

  defp non_blank(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp non_blank(_value), do: nil
end

defmodule HalC2Plugins.Memory.Nodes.Save do
  @moduledoc """
  The `memory.save` flow node: validates and redacts approved candidate entries
  through `HalC2Plugins.Memory.Graph.check/2` and persists them into the memory graph
  with their original thread/provider/model provenance.

  What it saves is trusted as `"human-approved"` only when its Candidate comes straight
  from the Approved output of a proposal a person approved in this run (`ctx.approved?`);
  otherwise, a proposal set to apply without asking say, as `"flow"`.

  A candidate from `memory.extract` carries the mark of memory as it read the turn: one
  whose scope was forgotten since is refused (`HalC2Plugins.Memory.flow_save/6`).
  """

  alias HalC2Plugins.Memory
  alias HalC2Plugins.Memory.{Graph, Guard}

  @scopes [
    %{"value" => "", "label" => "From candidate"},
    %{"value" => "project", "label" => "Project"},
    %{"value" => "user", "label" => "User"}
  ]

  def spec do
    %{
      "type" => "save",
      "label" => "Save to memory",
      "description" =>
        "Persists approved entities, observations and relations into the memory graph, enforcing secret redaction and provenance.",
      "category" => "effect",
      "role" => "sink",
      "pluginId" => nil,
      "inputs" => [
        %{"id" => "candidate", "label" => "Candidate", "type" => "any", "optional" => false}
      ],
      "outputs" => [
        %{"id" => "result", "label" => "Result", "type" => "json"}
      ],
      "config" => [
        %{
          "key" => "scope",
          "label" => "Scope override",
          "type" => "choice",
          "options" => @scopes,
          "default" => "",
          "description" => "Optional scope override. Leave empty to use the candidate's scope."
        }
      ],
      "permissions" => ["projects:read"]
    }
  end

  def run(%{"candidate" => candidate}, config, ctx) when is_map(candidate) do
    op = candidate["op"] || "create"

    raw_input =
      if is_map(candidate["input"]),
        do: candidate["input"],
        else: Map.take(candidate, ["entities", "relations", "observations"])

    by_in = if is_map(candidate["by"]), do: candidate["by"], else: %{}

    with {:ok, checked, save_redactions} <- Graph.check(op, raw_input),
         {:ok, key, title} <- resolve_target_scope(config["scope"], candidate, by_in),
         by = build_provenance(by_in, approved?(ctx)),
         {:ok, summary} <- Memory.flow_save(key, title, op, checked, by, candidate["mark"]) do
      prior = if is_integer(candidate["redactions"]), do: candidate["redactions"], else: 0
      total_redactions = save_redactions + prior

      result =
        summary
        |> Map.put("scope", key)
        |> maybe_put_redacted(total_redactions)

      {:ok, %{"result" => result}}
    end
  end

  def run(_inputs, _config, _ctx),
    do: {:error, "Give a candidate object with entities, observations or relations to save."}

  defp resolve_target_scope("user", _candidate, _by), do: {:ok, "user", "You"}

  defp resolve_target_scope("project", candidate, by) do
    Memory.resolve_scope("project", candidate["projectId"], by["threadId"])
  end

  defp resolve_target_scope(_override, candidate, by) do
    case candidate["scope"] do
      "user" ->
        {:ok, "user", "You"}

      key when is_binary(key) and key != "" and key != "project" ->
        title = redact_optional(candidate["scopeTitle"]) || key
        {:ok, key, title}

      scope ->
        Memory.resolve_scope(scope, candidate["projectId"], by["threadId"])
    end
  end

  defp approved?(%{approved?: approved?}) when is_function(approved?, 1),
    do: approved?.("candidate") == true

  defp approved?(_ctx), do: false

  defp build_provenance(by, approved?) do
    %{
      "tier" => if(approved?, do: "human-approved", else: "flow"),
      "threadId" => non_blank(by["threadId"]),
      "threadTitle" => redact_optional(by["threadTitle"]),
      "provider" => non_blank(by["provider"]),
      "model" => non_blank(by["model"])
    }
  end

  defp maybe_put_redacted(result, 0), do: result

  defp maybe_put_redacted(result, n) do
    Map.put(
      result,
      "redacted",
      "#{n} secret(s) were replaced by [redacted]; memory keeps none."
    )
  end

  defp redact_optional(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed |> Guard.redact() |> elem(0)
    end
  end

  defp redact_optional(_value), do: nil

  defp non_blank(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp non_blank(_value), do: nil
end

defmodule HalC2Plugins.Memory.Nodes.Search do
  @moduledoc """
  The `memory.search` flow node: searches shared memory for entities matching a query
  in the user scope, a project scope, or both.
  """

  alias HalC2Plugins.Memory

  @scopes [
    %{"value" => "both", "label" => "User and project"},
    %{"value" => "project", "label" => "Project"},
    %{"value" => "user", "label" => "User"}
  ]

  def spec do
    %{
      "type" => "search",
      "label" => "Search memory",
      "description" =>
        "Searches shared memory for entities whose name, type or observations match every word of a query.",
      "category" => "read",
      "role" => "step",
      "pluginId" => nil,
      "inputs" => [
        %{"id" => "query", "label" => "Query", "type" => "text", "optional" => true},
        %{"id" => "thread", "label" => "Thread", "type" => "thread", "optional" => true}
      ],
      "outputs" => [
        %{"id" => "entities", "label" => "Entities", "type" => "list"},
        %{"id" => "result", "label" => "Result", "type" => "json"}
      ],
      "config" => [
        %{
          "key" => "query",
          "label" => "Query",
          "type" => "text",
          "description" => "Words to search for when no Query input is wired."
        },
        %{
          "key" => "scope",
          "label" => "Scope",
          "type" => "choice",
          "options" => @scopes,
          "default" => "both"
        },
        %{
          "key" => "projectId",
          "label" => "Project",
          "type" => "text",
          "description" => "Project id whose memory to search when no Thread input is wired."
        }
      ],
      "permissions" => ["projects:read"]
    }
  end

  def run(inputs, config, _ctx) do
    query = non_blank(inputs["query"]) || non_blank(config["query"])
    thread = if is_map(inputs["thread"]), do: inputs["thread"], else: %{}
    thread_id = non_blank(thread["threadId"])
    project_id = project_id(thread, thread_id, config)

    if query == nil do
      {:error, "Give a query to search memory."}
    else
      with {:ok, scopes} <- Memory.resolve_read_scopes(config["scope"], project_id, thread_id),
           {:ok, found} <- Memory.flow_search(scopes, query) do
        {:ok, %{"entities" => found["entities"], "result" => found}}
      end
    end
  end

  defp non_blank(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp non_blank(_value), do: nil

  # A wired Thread's own project, read from the thread when the value names none; the
  # configured project only when no Thread is wired.
  defp project_id(thread, nil, config),
    do: non_blank(thread["projectId"]) || non_blank(config["projectId"])

  defp project_id(thread, _thread_id, _config), do: non_blank(thread["projectId"])
end

defmodule HalC2Plugins.Memory.Nodes.Read do
  @moduledoc """
  The `memory.read` flow node: reads an outline of entities and relations from shared
  memory, with an optional number of recent observations per entity.
  """

  alias HalC2Plugins.Memory

  @scopes [
    %{"value" => "both", "label" => "User and project"},
    %{"value" => "project", "label" => "Project"},
    %{"value" => "user", "label" => "User"}
  ]

  def spec do
    %{
      "type" => "read",
      "label" => "Read memory",
      "description" =>
        "Reads an outline of entities and relations from shared memory, with optional recent observations.",
      "category" => "read",
      "role" => "step",
      "pluginId" => nil,
      "inputs" => [
        %{"id" => "thread", "label" => "Thread", "type" => "thread", "optional" => true}
      ],
      "outputs" => [
        %{"id" => "entities", "label" => "Entities", "type" => "list"},
        %{"id" => "result", "label" => "Result", "type" => "json"}
      ],
      "config" => [
        %{
          "key" => "scope",
          "label" => "Scope",
          "type" => "choice",
          "options" => @scopes,
          "default" => "both"
        },
        %{
          "key" => "projectId",
          "label" => "Project",
          "type" => "text",
          "description" => "Project id whose memory to read when no Thread input is wired."
        },
        %{
          "key" => "observations",
          "label" => "Recent observations per entity",
          "type" => "number",
          "default" => 0,
          "description" => "How many recent observations to include per entity (0 to 20)."
        }
      ],
      "permissions" => ["projects:read"]
    }
  end

  def run(inputs, config, _ctx) do
    thread = if is_map(inputs["thread"]), do: inputs["thread"], else: %{}
    thread_id = non_blank(thread["threadId"])
    project_id = project_id(thread, thread_id, config)
    observations = parse_observations(config["observations"])

    with {:ok, scopes} <- Memory.resolve_read_scopes(config["scope"], project_id, thread_id),
         {:ok, found} <- Memory.flow_read(scopes, observations) do
      {:ok, %{"entities" => found["entities"], "result" => found}}
    end
  end

  defp parse_observations(n) when is_integer(n), do: n |> max(0) |> min(20)
  defp parse_observations(n) when is_float(n), do: n |> trunc() |> max(0) |> min(20)
  defp parse_observations(_), do: 0

  defp non_blank(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp non_blank(_value), do: nil

  defp project_id(thread, nil, config),
    do: non_blank(thread["projectId"]) || non_blank(config["projectId"])

  defp project_id(thread, _thread_id, _config), do: non_blank(thread["projectId"])
end

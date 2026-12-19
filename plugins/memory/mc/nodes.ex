defmodule HalC2Plugins.Memory.Nodes.Extract do
  @moduledoc """
  The `memory.extract` flow node: reads a finished turn's text and metadata, checks
  the plugin's synchronous taint guard for the thread, extracts durable candidate
  entities and observations, redacts secrets through `HalC2Plugins.Memory.Graph.check/2`,
  and emits a `candidate` payload for the core `proposal` node.

  Turns that did not complete, have no extractable candidates, or came from a thread
  the memory plugin has not cleanly followed (or that took in outside content), or whose
  thread has no project when the scope is project, are skipped on the `skipped` branch without emitting `candidate`, so downstream
  `proposal` and `memory.save` nodes are skipped cleanly.
  """

  alias HalC2Plugins.Memory
  alias HalC2Plugins.Memory.{Graph, Guard}

  @max_items 50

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
    project_id = non_blank(thread["projectId"]) || non_blank(event["projectId"])
    status = non_blank(inputs["status"]) || non_blank(event["status"])
    text = inputs["text"] || event["text"] || ""

    cond do
      status != nil and status != "completed" ->
        skip("turn ended with status #{status}")

      not is_binary(text) or String.trim(text) == "" ->
        skip("turn has no text")

      true ->
        extract_for_thread(thread_id, project_id, thread, event, text, config)
    end
  end

  defp extract_for_thread(thread_id, project_id, thread, event, text, config) do
    case Memory.inspect_thread(thread_id) do
      {:skip, reason} ->
        skip(reason)

      {:error, message} ->
        {:error, message}

      {:ok, agent_info} ->
        thread_title = Memory.thread_title_for(thread_id, thread["title"] || event["threadTitle"])
        default_entity = thread_title || "general"
        default_type = non_blank(config["entityType"]) || "note"

        case extract_entities(text, default_entity, default_type) do
          [] ->
            skip("no candidate memories found in turn")

          entities ->
            build_candidate(
              entities,
              config["scope"],
              project_id,
              thread_id,
              thread_title,
              agent_info
            )
        end
    end
  end

  defp build_candidate(entities, scope, project_id, thread_id, thread_title, agent_info) do
    with {:ok, checked, redactions} <-
           Graph.check("create", %{"entities" => entities, "relations" => []}),
         {:ok, scope_key, scope_title} <- candidate_scope(scope, project_id, thread_id) do
      by = %{
        "threadId" => thread_id,
        "threadTitle" => thread_title,
        "provider" => agent_info["provider"],
        "model" => agent_info["model"]
      }

      summary = format_summary(scope_title, thread_title, checked["entities"], redactions)

      {:ok,
       %{
         "candidate" => %{
           "scope" => scope_key,
           "scopeTitle" => scope_title,
           "projectId" => project_id,
           "op" => "create",
           "input" => checked,
           "by" => by,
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
  def extract_entities(text, default_entity \\ "general", default_type \\ "note")

  def extract_entities(text, default_entity, default_type) when is_binary(text) do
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

  def extract_entities(_text, _default_entity, _default_type), do: []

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
    body = String.trim(body)

    if body == "" do
      nil
    else
      case Regex.run(@entity_split, body) do
        [_, left, obs] ->
          if entity_prefix?(left) do
            {name, type} = split_entity_type(left, marker_type)
            build_entry(name, type, obs)
          else
            build_entry(default_entity, marker_type, body)
          end

        nil ->
          build_entry(default_entity, marker_type, body)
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

  defp build_entry(name, type, obs) do
    name = String.trim(name)
    type = String.trim(type)
    obs = String.trim(obs)

    if name != "" and type != "" and obs != "", do: {name, type, obs}
  end

  defp merge_entities(entries) do
    {order, by_name} =
      Enum.reduce(entries, {[], %{}}, fn {name, type, obs}, {order, by_name} ->
        case Map.get(by_name, name) do
          nil ->
            if length(order) >= @max_items do
              {order, by_name}
            else
              entity = %{"name" => name, "type" => type, "observations" => [obs]}
              {[name | order], Map.put(by_name, name, entity)}
            end

          entity ->
            observations = entity["observations"]

            updated =
              if obs in observations or length(observations) >= @max_items,
                do: entity,
                else: Map.put(entity, "observations", observations ++ [obs])

            {order, Map.put(by_name, name, updated)}
        end
      end)

    order
    |> Enum.reverse()
    |> Enum.map(&Map.fetch!(by_name, &1))
  end

  defp marker_type(marker, default_type) do
    case String.downcase(marker) do
      m when m in ["decision", "decisions"] -> "decision"
      m when m in ["convention", "conventions"] -> "convention"
      m when m in ["fact", "facts"] -> "fact"
      _ -> default_type
    end
  end

  defp format_summary(scope_title, thread_title, entities, redactions) do
    header =
      if is_binary(thread_title) and thread_title != "",
        do: "Remember in #{scope_title} (from #{thread_title}):",
        else: "Remember in #{scope_title}:"

    lines =
      for entity <- entities, obs <- entity["observations"] do
        "- #{entity["name"]} (#{entity["type"]}): #{obs}"
      end

    footer =
      if redactions > 0,
        do: ["(#{redactions} secret(s) redacted)"],
        else: []

    Enum.join([header | lines] ++ footer, "\n")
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
  with `tier: "human-approved"` and their original thread/provider/model provenance.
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

  def run(%{"candidate" => candidate}, config, _ctx) when is_map(candidate) do
    op = candidate["op"] || "create"

    raw_input =
      if is_map(candidate["input"]),
        do: candidate["input"],
        else: Map.take(candidate, ["entities", "relations", "observations"])

    by_in = if is_map(candidate["by"]), do: candidate["by"], else: %{}

    with {:ok, checked, save_redactions} <- Graph.check(op, raw_input),
         {:ok, key, title} <- resolve_target_scope(config["scope"], candidate, by_in),
         by = build_provenance(by_in),
         {:ok, summary} <- Memory.flow_save(key, title, op, checked, by) do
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

  defp build_provenance(by) do
    %{
      "tier" => "human-approved",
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
    project_id = non_blank(thread["projectId"]) || non_blank(config["projectId"])
    thread_id = non_blank(thread["threadId"])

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
    project_id = non_blank(thread["projectId"]) || non_blank(config["projectId"])
    thread_id = non_blank(thread["threadId"])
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
end

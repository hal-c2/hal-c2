defmodule HalC2Plugins.Memory.Graph do
  @moduledoc """
  The memory graph as plain data, with every change the plugin makes to it. The
  plugin process (`HalC2Plugins.Memory`) keeps one and saves it after each change.

      %{
        "scopes" => %{key => %{"title", "entities" => %{name => entity}, "relations" => [relation]}},
        "pending" => [proposal],
        "gen" => string,
        "next" => integer,
        "forgotten" => %{key => integer},
        "afresh" => true
      }

  Ids are `"<o|p><gen>-<next>"`: `gen` is drawn afresh for every new graph, so an id a
  page still shows from an earlier graph (one set aside by Start afresh, say) never
  names something in this one, whatever the clock did in between. `forgotten` holds,
  for each scope forgotten (`forgotten/2`), the `next` it was forgotten at: a change
  read from memory before then, a flow's waiting proposal say, is not saved to it.
  `afresh` marks a graph Start afresh made: it cannot know what the one set aside
  forgot, so nothing read from another graph is saved to it.

  A scope's key is `"user"` or a project's (`HalC2Plugins.Memory.Guard.project_key/2`).
  An entity is `%{"name", "type", "observations" => [observation]}`, an observation
  `%{"id", "content", "tier", "threadId", "threadTitle", "provider", "model", "at"}`
  (`tier` `"human-approved"` for what the user wrote or approved, `"agent"` for what an
  agent wrote, `"flow"` for what a flow saved with no person approving it,
  `"untrusted-external"` for what waits in a proposal), a relation `%{"from", "type", "to"}`
  of two entities of its scope. A proposal is a change an agent asked for while its
  thread had taken in outside content: `%{"id", "scope", "op", "input", "by", "reason",
  "at"}`, held until the user approves (`approve/3`) or rejects it.

  A change is one of three ops, each with its input already checked by `check/2`:
  `"create"` (`%{"entities" => [%{"name", "type", "observations"}], "relations" =>
  [%{"from", "type", "to"}]}`), `"observe"` (`%{"observations" => [%{"entity",
  "contents"}]}`) and `"delete"` (`%{"entities", "observations", "relations"}`, by name,
  id and triple). Text is redacted (`Guard.redact/1`) as it is checked.
  """

  alias HalC2Plugins.Memory.Guard

  @max_name 200
  @max_type 80
  @max_content 2_000
  @max_items 50
  @max_entities 2_000
  @max_observations 200
  @max_relations 5_000
  @max_pending 500
  @search_limit 20
  @open_limit 20
  @read_limit 200

  @doc "A graph with nothing in it and ids of its own."
  def new, do: %{"scopes" => %{}, "pending" => [], "gen" => gen(), "next" => 1}

  @doc "`graph` as read back from a file, given ids of its own if it has none."
  def with_gen(graph), do: Map.put_new_lazy(graph, "gen", &gen/0)

  defp gen, do: Base.url_encode64(:crypto.strong_rand_bytes(6), padding: false)

  @doc """
  `graph` with scope `key` marked forgotten at its `next`, which moves on: a change read
  while `next` was at most that is one from before the forgetting.
  """
  def forgotten(graph, key) do
    graph
    |> Map.put("forgotten", Map.put(graph["forgotten"] || %{}, key, graph["next"]))
    |> Map.put("next", graph["next"] + 1)
  end

  @doc "Whether `graph` has the shape this module keeps, as read back from a file."
  def valid?(%{"scopes" => scopes, "pending" => pending, "next" => next} = graph)
      when is_map(scopes) and is_list(pending) and is_integer(next) and
             (not is_map_key(graph, "gen") or is_binary(:erlang.map_get("gen", graph))) do
    Enum.all?(scopes, fn {key, scope} -> is_binary(key) and valid_scope?(scope) end) and
      Enum.all?(pending, &valid_proposal?/1) and valid_forgotten?(graph["forgotten"])
  end

  def valid?(_graph), do: false

  defp valid_forgotten?(nil), do: true

  defp valid_forgotten?(forgotten) when is_map(forgotten),
    do: Enum.all?(forgotten, fn {key, at} -> is_binary(key) and is_integer(at) end)

  defp valid_forgotten?(_forgotten), do: false

  defp valid_scope?(%{"title" => title, "entities" => entities, "relations" => relations})
       when (is_binary(title) or is_nil(title)) and is_map(entities) and is_list(relations) do
    Enum.all?(entities, fn {name, entity} -> valid_entity?(name, entity) end) and
      Enum.all?(relations, &valid_relation?/1)
  end

  defp valid_scope?(_scope), do: false

  defp valid_entity?(name, %{"name" => name, "type" => type, "observations" => observations})
       when is_binary(name) and is_binary(type) and is_list(observations),
       do:
         Enum.all?(
           observations,
           &match?(%{"id" => id, "content" => c} when is_binary(id) and is_binary(c), &1)
         )

  defp valid_entity?(_name, _entity), do: false

  defp valid_relation?(%{"from" => from, "type" => type, "to" => to}),
    do: is_binary(from) and is_binary(type) and is_binary(to)

  defp valid_relation?(_relation), do: false

  # A proposal is applied as it was checked when it was made; one whose input no longer
  # checks the same would apply what nobody checked.
  defp valid_proposal?(%{"id" => id, "scope" => scope, "op" => op, "input" => input, "by" => by})
       when is_binary(id) and is_binary(scope) and op in ["create", "observe", "delete"] and
              is_map(input) and is_map(by),
       do: match?({:ok, ^input, _}, check(op, input))

  defp valid_proposal?(_proposal), do: false

  @doc "The limits the tools describe, for the plugin's tool texts."
  def limits,
    do: %{
      content: @max_content,
      items: @max_items,
      entities: @max_entities,
      observations: @max_observations
    }

  # --- checking ---------------------------------------------------------------------------

  @doc """
  `{:ok, input, redactions}` with `input` trimmed, bounded and redacted, or
  `{:error, message}` saying what is wrong with it.
  """
  def check("create", input) when is_map(input) do
    with {:ok, entities} <- list(input, "entities"),
         {:ok, relations} <- list(input, "relations"),
         :ok <- some(entities ++ relations, "Give entities or relations to create."),
         {:ok, entities} <- each(entities, &entity/1),
         {:ok, relations} <- each(relations, &relation/1) do
      redacted(%{"entities" => entities, "relations" => relations})
    end
  end

  def check("observe", input) when is_map(input) do
    with {:ok, observations} <- list(input, "observations"),
         :ok <- some(observations, "Give observations to add."),
         {:ok, observations} <- each(observations, &observation/1) do
      redacted(%{"observations" => observations})
    end
  end

  def check("delete", input) when is_map(input) do
    with {:ok, entities} <- list(input, "entities"),
         {:ok, observations} <- list(input, "observations"),
         {:ok, relations} <- list(input, "relations"),
         :ok <- some(entities ++ observations ++ relations, "Give something to delete."),
         {:ok, entities} <- each(entities, &text(&1, "an entity name", @max_name)),
         {:ok, observations} <- each(observations, &text(&1, "an observation id", 40)),
         {:ok, relations} <- each(relations, &relation/1),
         :ok <- no_secrets([entities, observations, relations]) do
      {:ok, %{"entities" => entities, "observations" => observations, "relations" => relations},
       0}
    end
  end

  def check(op, _input), do: {:error, "There is no memory change #{inspect(op)}."}

  defp list(input, key) do
    case Map.get(input, key) || [] do
      items when is_list(items) and length(items) <= @max_items -> {:ok, items}
      items when is_list(items) -> {:error, "#{key}: at most #{@max_items} at once."}
      _ -> {:error, "#{key}: give a list."}
    end
  end

  # What memory holds is redacted, so a selector holding a secret matches nothing, and
  # a delete keeps its selectors as they were given: in a proposal, and on the page.
  defp no_secrets(selectors) do
    if elem(redact_all(selectors, 0), 1) == 0,
      do: :ok,
      else:
        {:error,
         "A name to delete looks like a secret; memory holds none, so nothing matches it."}
  end

  defp some([], message), do: {:error, message}
  defp some(_items, _message), do: :ok

  defp each(items, fun) do
    Enum.reduce_while(items, {:ok, []}, fn item, {:ok, acc} ->
      case fun.(item) do
        {:ok, value} -> {:cont, {:ok, [value | acc]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, values} -> {:ok, Enum.reverse(values)}
      error -> error
    end
  end

  defp entity(%{"name" => name} = entity) do
    with {:ok, name} <- text(name, "an entity name", @max_name),
         {:ok, type} <-
           text(entity["type"] || entity["entityType"] || "thing", "a type", @max_type),
         {:ok, contents} <- contents(entity["observations"] || []) do
      {:ok, %{"name" => name, "type" => type, "observations" => contents}}
    end
  end

  defp entity(_entity), do: {:error, "Each entity needs a name."}

  defp relation(%{"from" => from, "to" => to} = relation) do
    with {:ok, from} <- text(from, "a relation's from", @max_name),
         {:ok, to} <- text(to, "a relation's to", @max_name),
         {:ok, type} <-
           text(relation["type"] || relation["relationType"], "a relation's type", @max_type) do
      {:ok, %{"from" => from, "type" => type, "to" => to}}
    end
  end

  defp relation(_relation), do: {:error, "Each relation needs from, type and to."}

  defp observation(%{"entity" => entity} = observation) do
    with {:ok, entity} <- text(entity, "an entity name", @max_name),
         {:ok, contents} <- contents(observation["contents"] || [observation["content"]]),
         :ok <- some(contents, "Each observation needs contents.") do
      {:ok, %{"entity" => entity, "contents" => contents}}
    end
  end

  defp observation(_observation), do: {:error, "Each observation names its entity."}

  defp contents(contents) when is_list(contents) and length(contents) <= @max_items,
    do: each(Enum.reject(contents, &is_nil/1), &text(&1, "an observation", @max_content))

  defp contents(_contents),
    do: {:error, "Give observations as a list of at most #{@max_items} texts."}

  defp text(value, what, max) when is_binary(value) do
    value = String.trim(value)

    cond do
      value == "" -> {:error, "Give #{what}."}
      String.length(value) > max -> {:error, "#{what} is longer than #{max} characters."}
      true -> {:ok, value}
    end
  end

  defp text(_value, what, _max), do: {:error, "Give #{what} as text."}

  # Redacts every text of a checked input, counting what went.
  defp redacted(input) do
    {input, count} = redact_all(input, 0)
    {:ok, input, count}
  end

  defp redact_all(text, count) when is_binary(text) do
    {text, n} = Guard.redact(text)
    {text, count + n}
  end

  defp redact_all(list, count) when is_list(list) do
    {list, count} = Enum.map_reduce(list, count, &redact_all/2)
    {list, count}
  end

  defp redact_all(map, count) when is_map(map) do
    {pairs, count} =
      Enum.map_reduce(map, count, fn {key, value}, count ->
        {value, count} = redact_all(value, count)
        {{key, value}, count}
      end)

    {Map.new(pairs), count}
  end

  defp redact_all(other, count), do: {other, count}

  # --- changing ---------------------------------------------------------------------------

  @doc """
  Applies a checked change to scope `key` (titled `title`), each observation it adds
  carrying `by` (`%{"tier", "threadId", "threadTitle", "provider", "model"}`) and `at`.
  `{:ok, graph, summary}` or `{:error, message}` when it would pass a limit or names
  what the scope does not have.
  """
  def apply_op(graph, key, title, op, input, by, at) do
    scope = graph["scopes"][key] || %{"title" => title, "entities" => %{}, "relations" => []}
    scope = if title, do: Map.put(scope, "title", title), else: scope

    with {:ok, graph, scope, summary} <- change(graph, scope, op, input, by, at) do
      scopes =
        if scope["entities"] == %{} and key != "user",
          do: Map.delete(graph["scopes"], key),
          else: Map.put(graph["scopes"], key, scope)

      {:ok, %{graph | "scopes" => scopes}, summary}
    end
  end

  defp change(graph, scope, "create", input, by, at) do
    {graph, scope, created} =
      Enum.reduce(input["entities"], {graph, scope, []}, fn entity, {graph, scope, created} ->
        case scope["entities"][entity["name"]] do
          nil ->
            {graph, observations} = observations(graph, [], entity["observations"], by, at)

            new = %{
              "name" => entity["name"],
              "type" => entity["type"],
              "observations" => observations
            }

            {graph, put_in(scope, ["entities", entity["name"]], new), [entity["name"] | created]}

          old ->
            {graph, observations} =
              observations(graph, old["observations"], entity["observations"], by, at)

            {graph, put_in(scope, ["entities", entity["name"], "observations"], observations),
             created}
        end
      end)

    with :ok <- within(scope),
         {:ok, scope, related} <- relate(scope, input["relations"]) do
      {:ok, graph, scope, %{"created" => Enum.reverse(created), "related" => related}}
    end
  end

  defp change(graph, scope, "observe", input, by, at) do
    missing =
      for o <- input["observations"], scope["entities"][o["entity"]] == nil, do: o["entity"]

    if missing != [] do
      {:error,
       "No entity #{Enum.join(Enum.uniq(missing), ", ")} in this memory; create it first."}
    else
      {graph, scope, added} =
        Enum.reduce(input["observations"], {graph, scope, 0}, fn o, {graph, scope, added} ->
          old = scope["entities"][o["entity"]]["observations"]
          {graph, observations} = observations(graph, old, o["contents"], by, at)

          {graph, put_in(scope, ["entities", o["entity"], "observations"], observations),
           added + length(observations) - length(old)}
        end)

      with :ok <- within(scope), do: {:ok, graph, scope, %{"added" => added}}
    end
  end

  defp change(graph, scope, "delete", input, _by, _at) do
    names = MapSet.new(input["entities"])
    ids = MapSet.new(input["observations"])
    triples = MapSet.new(input["relations"])

    entities =
      for {name, entity} <- scope["entities"], not MapSet.member?(names, name), into: %{} do
        {name,
         Map.update!(entity, "observations", fn os ->
           Enum.reject(os, &MapSet.member?(ids, &1["id"]))
         end)}
      end

    relations =
      Enum.reject(scope["relations"], fn r ->
        MapSet.member?(triples, r) or MapSet.member?(names, r["from"]) or
          MapSet.member?(names, r["to"])
      end)

    # An entity deleted counts once, whatever it held; its relations count as relations.
    kept = Map.take(scope["entities"], Map.keys(entities))

    deleted =
      map_size(scope["entities"]) - map_size(entities) +
        (count_observations(%{"entities" => kept}) -
           count_observations(%{"entities" => entities})) +
        (length(scope["relations"]) - length(relations))

    {:ok, graph, %{scope | "entities" => entities, "relations" => relations},
     %{"deleted" => deleted}}
  end

  # New contents after the old, skipping any the entity already holds word for word.
  defp observations(graph, old, contents, by, at) do
    held = MapSet.new(old, & &1["content"])

    {new, {graph, _held}} =
      Enum.flat_map_reduce(contents, {graph, held}, fn content, {graph, held} ->
        if MapSet.member?(held, content) do
          {[], {graph, held}}
        else
          {id, graph} = next_id(graph, "o")
          observation = Map.merge(by, %{"id" => id, "content" => content, "at" => at})
          {[observation], {graph, MapSet.put(held, content)}}
        end
      end)

    {graph, old ++ new}
  end

  defp relate(scope, relations) do
    missing =
      for r <- relations, name <- [r["from"], r["to"]], scope["entities"][name] == nil, do: name

    if missing != [] do
      {:error,
       "No entity #{Enum.join(Enum.uniq(missing), ", ")} in this memory; create it first."}
    else
      new = Enum.reject(Enum.uniq(relations), &(&1 in scope["relations"]))

      if length(scope["relations"]) + length(new) > @max_relations,
        do: {:error, "This memory holds at most #{@max_relations} relations; delete some first."},
        else: {:ok, %{scope | "relations" => scope["relations"] ++ new}, length(new)}
    end
  end

  defp within(scope) do
    cond do
      map_size(scope["entities"]) > @max_entities ->
        {:error, "This memory holds at most #{@max_entities} entities; delete some first."}

      Enum.any?(Map.values(scope["entities"]), &(length(&1["observations"]) > @max_observations)) ->
        {:error,
         "An entity holds at most #{@max_observations} observations; delete stale ones first."}

      true ->
        :ok
    end
  end

  defp count_observations(scope),
    do: scope["entities"] |> Map.values() |> Enum.map(&length(&1["observations"])) |> Enum.sum()

  defp next_id(graph, prefix),
    do: {"#{prefix}#{graph["gen"]}-#{graph["next"]}", %{graph | "next" => graph["next"] + 1}}

  @doc """
  Holds a checked change to scope `key` as a proposal for the user: `{:ok, graph, id}`,
  or `{:error, message}` when the review queue is full.
  """
  def propose(graph, key, title, op, input, by, reason, at) do
    if length(graph["pending"]) >= @max_pending do
      {:error,
       "The user's review queue already holds #{@max_pending} memory proposals; nothing more can wait there."}
    else
      {id, graph} = next_id(graph, "p")

      proposal = %{
        "id" => id,
        "scope" => key,
        "title" => title,
        "op" => op,
        "input" => input,
        "by" => by,
        "reason" => reason,
        "at" => at
      }

      {:ok, %{graph | "pending" => graph["pending"] ++ [proposal]}, id}
    end
  end

  @doc """
  Applies proposal `id` as the user approved it: its observations are `"human-approved"`,
  keeping the thread that proposed them. `{:ok, graph, summary}`, or `{:error,
  message}` with the proposal still waiting when it no longer applies.
  """
  def approve(graph, id, at) do
    case Enum.find(graph["pending"], &(&1["id"] == id)) do
      nil ->
        {:error, "There is no memory proposal #{id}."}

      p ->
        by = Map.put(p["by"], "tier", "human-approved")

        with {:ok, graph, summary} <-
               apply_op(graph, p["scope"], p["title"], p["op"], p["input"], by, at),
             do: {:ok, drop(graph, id), summary}
    end
  end

  @doc "Drops proposal `id` unapplied: `{:ok, graph}` or `{:error, message}`."
  def reject(graph, id) do
    if Enum.any?(graph["pending"], &(&1["id"] == id)),
      do: {:ok, drop(graph, id)},
      else: {:error, "There is no memory proposal #{id}."}
  end

  defp drop(graph, id),
    do: %{graph | "pending" => Enum.reject(graph["pending"], &(&1["id"] == id))}

  @doc """
  Replaces observation `id`'s content in scope `key` with the user's `content`
  (checked and redacted), making it `"human-approved"`: `{:ok, graph}` or `{:error, message}`.
  """
  def edit(graph, key, id, content, at) do
    with {:ok, content} <- text(content, "an observation", @max_content),
         {content, _} = Guard.redact(content),
         {:ok, name} <- holder(graph, key, id) do
      update = fn os ->
        Enum.map(os, fn
          %{"id" => ^id} = o ->
            Map.merge(o, %{"content" => content, "tier" => "human-approved", "editedAt" => at})

          o ->
            o
        end)
      end

      {:ok, update_in(graph, ["scopes", key, "entities", name, "observations"], update)}
    end
  end

  # The entity of scope `key` holding observation `id`.
  defp holder(graph, key, id) do
    entities = get_in(graph, ["scopes", key, "entities"]) || %{}

    case Enum.find(entities, fn {_, e} -> Enum.any?(e["observations"], &(&1["id"] == id)) end) do
      {name, _} -> {:ok, name}
      nil -> {:error, "There is no observation #{id} in this memory."}
    end
  end

  # The scopes of `keys` the graph has, in that order.
  defp scopes(graph, keys),
    do: for(key <- keys, scope <- List.wrap(graph["scopes"][key]), do: {key, scope})

  # --- reading ----------------------------------------------------------------------------

  @doc """
  The entities of scopes `keys` matching every word of `query` in their name, type or
  an observation, best first: those whose name matches, then the rest. Each comes with
  the observations that match, at most 5.
  """
  def search(graph, keys, query) do
    words = query |> String.downcase() |> String.split(~r/\s+/, trim: true)

    for {key, scope} <- scopes(graph, keys),
        {_, entity} <- scope["entities"],
        hits <- [hits(entity, words)],
        hits != nil do
      {hits.rank, key, entity["name"],
       %{
         "scope" => key,
         "name" => entity["name"],
         "type" => entity["type"],
         "observations" => Enum.map(Enum.take(hits.observations, 5), &shown/1)
       }}
    end
    |> Enum.sort()
    |> Enum.take(@search_limit)
    |> Enum.map(&elem(&1, 3))
  end

  defp hits(_entity, []), do: nil

  defp hits(entity, words) do
    name = String.downcase(entity["name"] <> " " <> entity["type"])
    texts = Enum.map(entity["observations"], &{&1, String.downcase(&1["content"])})
    all = name <> " " <> Enum.map_join(texts, " ", &elem(&1, 1))

    if Enum.all?(words, &String.contains?(all, &1)) do
      matching = for {o, text} <- texts, Enum.any?(words, &String.contains?(text, &1)), do: o

      %{
        rank: if(Enum.all?(words, &String.contains?(name, &1)), do: 0, else: 1),
        observations: matching
      }
    end
  end

  @doc """
  Entities `names` of scopes `keys` with all their observations and every relation
  that touches them, at most #{@open_limit} entities.
  """
  def open(graph, keys, names) do
    wanted = MapSet.new(names)

    opened =
      for {key, scope} <- scopes(graph, keys),
          {name, e} <- Enum.sort(scope["entities"]),
          MapSet.member?(wanted, name),
          do: {key, name, e}

    opened = Enum.take(opened, @open_limit)
    shown = MapSet.new(opened, fn {key, name, _} -> {key, name} end)

    entities =
      for {key, name, e} <- opened do
        %{
          "scope" => key,
          "name" => name,
          "type" => e["type"],
          "observations" => Enum.map(e["observations"], &shown/1)
        }
      end

    relations =
      for {key, scope} <- scopes(graph, keys),
          r <- scope["relations"],
          MapSet.member?(shown, {key, r["from"]}) or MapSet.member?(shown, {key, r["to"]}),
          do: Map.put(r, "scope", key)

    %{"entities" => entities, "relations" => relations}
  end

  @doc """
  An outline of scopes `keys`: each entity's name, type, observation count and its
  newest `observation_limit` observations, and the relations, at most #{@read_limit}
  entities (most observed first) and the relations among them; `truncated` when more
  were left out.
  """
  def read(graph, keys, observation_limit) do
    all =
      for {key, scope} <- scopes(graph, keys), {name, e} <- scope["entities"], do: {key, name, e}

    kept =
      all
      |> Enum.sort_by(fn {key, name, e} -> {-length(e["observations"]), key, name} end)
      |> Enum.take(@read_limit)

    names = MapSet.new(kept, fn {key, name, _} -> {key, name} end)

    relations =
      for {key, scope} <- scopes(graph, keys),
          r <- scope["relations"],
          MapSet.member?(names, {key, r["from"]}) and MapSet.member?(names, {key, r["to"]}),
          do: Map.put(r, "scope", key)

    %{
      "entities" =>
        for {key, name, e} <- Enum.sort_by(kept, fn {key, name, _} -> {key, name} end) do
          %{
            "scope" => key,
            "name" => name,
            "type" => e["type"],
            "observationCount" => length(e["observations"]),
            "observations" =>
              e["observations"] |> Enum.take(-observation_limit) |> Enum.map(&shown/1)
          }
        end,
      "relations" => relations,
      "truncated" => length(all) > length(kept)
    }
  end

  # What an agent is shown of an observation: what it says, how far to trust it and
  # where it came from.
  defp shown(o), do: Map.take(o, ~w(id content tier provider threadTitle at))
end

defmodule HalC2.Patch do
  @moduledoc """
  Entity patches, the unit of the event log and of client sync.

  An entity is a JSON-shaped map. A patch records only what changed between two
  versions of it:

    * `"s"` (set) - fields whose value changed or appeared
    * `"a"` (append) - string fields that grew by a suffix; only the suffix is stored
    * `"u"` (unset) - fields that disappeared
    * `"d"` (delete) - the entity is removed first; with nothing else in the patch
      the entity is gone, with `"s"` it is replaced
    * `"q"` (quiet) - a read-state change such as a visit, not activity: it does not
      move the stream's `updated_at`

  Streaming assistant text, reasoning, and command output therefore cost their new
  bytes, not their whole length, on every update. `diff/2` returns `:unchanged` when
  nothing changed, so identical re-emits never reach the log.
  """

  @type entity :: %{optional(String.t()) => term}
  @type t :: %{optional(String.t()) => map | [String.t()] | true}

  @doc "The patch that removes an entity."
  @spec delete() :: t
  def delete, do: %{"d" => true}

  @spec diff(entity | nil, entity) :: t | :unchanged
  def diff(nil, next), do: %{"s" => next}

  def diff(prev, next) do
    {set, append} =
      Enum.reduce(next, {%{}, %{}}, fn {field, value}, {set, append} ->
        case Map.fetch(prev, field) do
          {:ok, ^value} ->
            {set, append}

          {:ok, old}
          when is_binary(old) and is_binary(value) and byte_size(value) > byte_size(old) ->
            size = byte_size(old)

            case value do
              <<^old::binary-size(^size), suffix::binary>> ->
                {set, Map.put(append, field, suffix)}

              _ ->
                {Map.put(set, field, value), append}
            end

          _ ->
            {Map.put(set, field, value), append}
        end
      end)

    unset = for {field, _} <- prev, not Map.has_key?(next, field), do: field

    %{"s" => set, "a" => append, "u" => unset}
    |> Map.reject(fn {_, v} -> v == %{} or v == [] end)
    |> case do
      empty when map_size(empty) == 0 -> :unchanged
      patch -> patch
    end
  end

  @doc """
  Merges two consecutive patches into one, so that
  `apply(apply(e, p1), p2) == apply(e, compose(p1, p2))` for any entity `e`. Socket
  processes use it to collapse a burst of streaming updates before sending.
  """
  @spec compose(t, t) :: t
  # A void patch (`HalC2.StreamState.void?/1`) changes nothing.
  def compose(p1, %{"s" => nil} = p2) when map_size(p2) == 1, do: p1
  def compose(%{"s" => nil} = p1, p2) when map_size(p1) == 1, do: p2

  def compose(p1, p2) when is_map_key(p1, "q") or is_map_key(p2, "q") do
    # A merged patch is quiet only if every part of it was. A part with nothing in it
    # is quiet too, so the empty patch stays an identity.
    quiet? = quiet?(p1) and quiet?(p2)
    merged = compose(Map.delete(p1, "q"), Map.delete(p2, "q"))
    if quiet?, do: Map.put(merged, "q", true), else: merged
  end

  def compose(_p1, %{"d" => true} = p2), do: p2
  # A delete followed by a replacement stays a delete: p2 applies to the replacement.
  def compose(%{"d" => true} = p1, p2), do: Map.put(compose(Map.delete(p1, "d"), p2), "d", true)

  def compose(p1, p2) do
    {s1, a1, u1} = parts(p1)
    {s2, a2, u2} = parts(p2)

    # p1's appends to a field it sets extend that set value, as applying p1 does.
    s1 =
      Enum.reduce(Map.take(a1, Map.keys(s1)), s1, fn {f, suffix}, s ->
        Map.update!(s, f, &(&1 <> suffix))
      end)

    a1 = Map.drop(a1, Map.keys(s1))

    # p2's unsets and sets override whatever p1 did to those fields.
    s = s1 |> Map.drop(u2) |> Map.merge(s2)
    a = a1 |> Map.drop(u2) |> Map.drop(Map.keys(s2))
    u = Enum.uniq((u1 -- Map.keys(s2)) ++ u2)

    # p2 appends extend p1's set value or p1's pending append for the same field.
    {s, a} =
      Enum.reduce(a2, {s, a}, fn {field, suffix}, {s, a} ->
        if Map.has_key?(s, field),
          do: {Map.update!(s, field, &(&1 <> suffix)), a},
          else: {s, Map.update(a, field, suffix, &(&1 <> suffix))}
      end)

    # A field the composed patch keeps is one that either part had. "s" can be empty
    # and still create an entity, and an empty patch on an absent entity creates none,
    # so emptiness has to survive composition.
    for {field, value} <- [{"s", s}, {"a", a}, {"u", u}],
        Map.has_key?(p1, field) or Map.has_key?(p2, field),
        into: %{},
        do: {field, value}
  end

  defp parts(patch),
    do: {Map.get(patch, "s", %{}), Map.get(patch, "a", %{}), Map.get(patch, "u", [])}

  defp quiet?(patch), do: Map.get(patch, "q") == true or Map.delete(patch, "q") == %{}

  @doc """
  Whether `patch` has the shape of one: only the parts above, each of its own type, or
  the void patch (`HalC2.StreamState.void?/1`). `apply/2` takes any other for granted.
  """
  @spec valid?(term) :: boolean
  # Every stored row is asked, and nearly all of them set fields or append, and no more.
  def valid?(%{"s" => set} = patch) when map_size(patch) == 1, do: is_map(set) or set == nil
  def valid?(%{"a" => append} = patch) when map_size(patch) == 1, do: append?(append)

  def valid?(%{} = patch) do
    Enum.all?(patch, fn
      {"s", set} -> is_map(set)
      {"a", append} -> append?(append)
      {"u", unset} -> is_list(unset) and Enum.all?(unset, &is_binary/1)
      {part, true} when part in ["d", "q"] -> true
      _ -> false
    end)
  end

  def valid?(_patch), do: false

  defp append?(append), do: is_map(append) and :lists.all(&is_binary/1, Map.values(append))

  @doc """
  Whether a `valid?/1` patch can be applied to `entity`: what it appends to is a string
  there, or absent, once its other parts are applied. Only a patch that appends asks.
  """
  @spec applies?(entity | nil, t) :: boolean
  def applies?(entity, %{"a" => append} = patch) when map_size(patch) == 1,
    do: entity == nil or text?(Map.keys(append), entity)

  def applies?(entity, %{"a" => append} = patch) do
    entity = if patch["d"] == true, do: %{}, else: entity || %{}
    fields = Map.keys(append) -- Map.get(patch, "u", [])
    text?(fields, Map.merge(entity, Map.get(patch, "s", %{})))
  end

  def applies?(_entity, _patch), do: true

  defp text?([], _entity), do: true

  defp text?([field | fields], entity) do
    case entity do
      %{^field => value} when not is_binary(value) -> false
      _ -> text?(fields, entity)
    end
  end

  @doc """
  Applies a patch, returning `nil` when it deletes the entity. Appended strings are
  copied so they never pin a decoded row.
  """
  @spec apply(entity | nil, t) :: entity | nil
  # Quiet first: a quiet delete must still answer nil, not an empty entity.
  def apply(entity, %{"q" => true} = patch), do: __MODULE__.apply(entity, Map.delete(patch, "q"))

  # An empty patch changes nothing, so it does not create an entity out of nothing.
  def apply(nil, patch) when map_size(patch) == 0, do: nil
  def apply(_entity, %{"d" => true} = patch) when map_size(patch) == 1, do: nil
  def apply(_entity, %{"d" => true} = patch), do: __MODULE__.apply(nil, Map.delete(patch, "d"))

  def apply(entity, patch) do
    entity = Map.merge(entity || %{}, Map.get(patch, "s", %{}))
    entity = Map.drop(entity, Map.get(patch, "u", []))

    Enum.reduce(Map.get(patch, "a", %{}), entity, fn {field, suffix}, acc ->
      Map.update(acc, field, :binary.copy(suffix), &(&1 <> suffix))
    end)
  end
end

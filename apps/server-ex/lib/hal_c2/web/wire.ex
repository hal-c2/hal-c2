defmodule HalC2.Web.Wire do
  @moduledoc """
  Thread entities as they go to clients. The MC keeps the whole of a command's
  output, a file change's diff, and a handoff's history, but clients never show
  them, so they stay off the socket. A failed command keeps the fact that it failed, and
  a file change says with `hasDiff` that its diff can be asked for
  (`HalC2.Orchestration.FileDiff.diff?/1`, `orchestration.getFileChangeDiff`).
  A provider-defined tool's output goes as the ids its result named and whether it
  failed (`compact_output/1`), which is all the clients' tool summaries read of it.
  The images of a Codex tool call stored before calls had `attachments` are among its
  output, or beside a structured one as `images`: they go as its `attachments` too.
  Subagent text and dynamic tool values past their limits are cut or summarized.
  Subagent text that grows by appends is cut to the same text, so what a client folds
  from patches is what a snapshot of the same stream shows it.
  A turn's changed files go as the first 200 of them, with what all of them come to in
  `filesTotal` when there are more: a turn can change tens of thousands. The turn's diff
  is read from its checkpoint's git refs, never from this list.

  Events carry patches, not entities, so a patch is trimmed by the type of the turn
  item it changes, which the stream that owns the item knows.

  Trimming happens on the MC that owns the thread (`HalC2.Streams.Server`), once for
  all of a stream's clients and before anything crosses to another MC. `version/0`
  is part of a stream's handle, so a client that kept a thread trimmed by other
  rules starts over.
  """

  alias HalC2.Orchestration.FileDiff

  @version 9
  @max_detail 32_768
  @truncated "\n… output truncated for transport"
  @cut_keys ~w(prompt progress result)
  @max_dynamic 16_384
  @max_files 200
  @dropped %{
    "command_execution" => ~w(output),
    "file_change" => ~w(diffStr oldStr newStr output)
  }

  @doc "Changes whenever what `entity/2` or `patch/4` leave out or add does."
  def version, do: @version

  @doc "A snapshot row's entity, trimmed."
  def entity("turn-item", item), do: turn_item(item)
  def entity("context-handoff", handoff), do: handoff(handoff)
  def entity("checkpoint", checkpoint), do: changed_files(checkpoint)
  def entity(_kind, entity), do: entity

  @doc """
  An event's patch, trimmed, or nil when nothing the client would use is left.
  `type` is the turn item's type when the patch is to one, and `was` the entity just
  before the patch (or its `cut_basis/1`): how much of a subagent's text the client
  already holds is read from it. With `was` nil an append is taken to grow an empty
  field, which is right only where the text appended to is known to be within the
  limit or reset by the patch itself: `replay_patch/3` is the one place that passes
  it for a text whose current length it has checked, and the live path passes the
  item (or its basis) an append grows, nil only for an item not there before.
  """
  def patch(kind, patch, type, was)

  def patch("turn-item", patch, type, was),
    do: turn_item_patch(get_in(patch, ["s", "type"]) || type, patch, was) |> nonempty()

  def patch("context-handoff", patch, _type, _was),
    do: patch |> drop(~w(history delivery)) |> set("summaryText", "") |> nonempty()

  def patch("checkpoint", patch, _type, _was), do: changed_files_patch(patch)
  def patch(_kind, patch, _type, _was), do: patch

  # Whether `patch` appends to a subagent text that `entity`, the item as it is now,
  # holds past the limit. A client that has not followed the item's appends one by one
  # (a replay) cannot be handed them cut; it is sent the item whole instead. Only
  # `replay_patch/3` decides that, so the check stays in here with it. Deliberately
  # conservative: a key the patch itself resets (its `s`/`u`/`d`) still counts,
  # though `patch/4` could trim that append exactly from the reset — production
  # patches almost never carry reset and append for one field (`Patch.diff/2`
  # never emits it, `Patch.compose/2` folds it into a set), so the whole-item
  # replacement that costs stays the rare path, kept for simplicity.
  defp appends_past_limit?("turn-item", %{"a" => appended}, %{"type" => "subagent"} = entity)
       when is_map(appended),
       do:
         Enum.any?(@cut_keys, &(is_map_key(appended, &1) and text_size(entity[&1]) > @max_detail))

  # A tool's output is sent as `compact_output/1` of the whole text, which an append
  # to it changes in ways the suffix alone cannot say.
  defp appends_past_limit?("turn-item", %{"a" => %{"output" => _}}, %{"type" => "dynamic_tool"}),
    do: true

  defp appends_past_limit?(_kind, _patch, _entity), do: false

  @doc """
  Whether `patch` can change a subagent item's `cut_basis/1`: it sets, appends to
  or unsets one of the cut texts, or deletes (replaces) the item. A patch that
  cannot leaves the basis as it was, and its trimming does not read `was`, so a
  caller folding a commit's bases can skip the fold for it.
  """
  def changes_cut_text?(patch) do
    patch["d"] == true or
      Enum.any?(@cut_keys, fn key ->
        key in List.wrap(patch["u"]) or
          (is_map(patch["s"]) and is_map_key(patch["s"], key)) or
          (is_map(patch["a"]) and is_map_key(patch["a"], key))
      end)
  end

  @doc """
  What a replay sends for one merged event (`HalC2.Streams.View.replayed/3`): the
  events since a client's offset coalesced into `patch`, against `entity` as it is
  now. `:replacement` when the patch appends to a subagent text past the limit now:
  the text it grows at the client's offset is not known, so the caller sends the
  item whole, cut as `entity/2` has it. Else `{:patch, trimmed}` or nil when
  nothing is left. Text within the limit now was within it at the offset too,
  unless the patch resets it, which `patch/4` reads from the patch itself; that is
  the check under which this, the one caller that may, hands `patch/4` an empty
  `was`.
  """
  def replay_patch(kind, patch, entity) do
    if appends_past_limit?(kind, patch, entity) do
      :replacement
    else
      case patch(kind, patch, entity && entity["type"], nil) do
        nil -> nil
        trimmed -> {:patch, trimmed}
      end
    end
  end

  @doc """
  What `patch/4` reads of a subagent item as `was`: its texts, each kept to the bytes
  that decide how it is cut (the first `#{@max_detail}` and whether there are more),
  however long it has grown.
  """
  def cut_basis(nil), do: nil

  def cut_basis(item) do
    Map.new(Map.take(item, @cut_keys), fn
      {key, text} when is_binary(text) and byte_size(text) > @max_detail ->
        {key, binary_part(text, 0, @max_detail + 1)}

      field ->
        field
    end)
  end

  @doc """
  What `patch/4` reads of a provider-defined tool item as `was`: its output, a text
  kept to the bytes that decide its compact form (the first `#{@max_dynamic}` and
  whether there are more), however long it has grown.
  """
  def tool_basis(nil), do: nil

  def tool_basis(item) do
    case Map.take(item, ["output"]) do
      %{"output" => text} when is_binary(text) and byte_size(text) > @max_dynamic ->
        %{"output" => binary_part(text, 0, @max_dynamic + 1)}

      basis ->
        basis
    end
  end

  @doc """
  `patch` with its subagent texts kept to what `cut_basis/1` keeps, so that applied to
  an item's basis it gives the patched item's basis, without growing a long text.
  """
  def cut_basis_patch(patch) do
    Enum.reduce(~w(s a), patch, fn op, patch ->
      case patch do
        %{^op => %{} = fields} -> %{patch | op => cut_basis_fields(fields)}
        _ -> patch
      end
    end)
  end

  defp cut_basis_fields(fields) do
    Enum.reduce(@cut_keys, fields, fn key, fields ->
      case fields do
        %{^key => text} when is_binary(text) and byte_size(text) > @max_detail ->
          %{fields | key => binary_part(text, 0, @max_detail + 1)}

        _ ->
          fields
      end
    end)
  end

  # --- turn items ----------------------------------------------------------------

  defp turn_item(item), do: item |> turn_item_type() |> app_result()

  # An MCP app's tool result is the tool's whole output, so it is bounded as an
  # output is. The stored item keeps it whole.
  defp app_result(%{"mcpApp" => %{"toolResult" => result} = app} = item),
    do: %{item | "mcpApp" => %{app | "toolResult" => summarize(result)}}

  defp app_result(item), do: item

  defp turn_item_type(%{"type" => "command_execution"} = item) do
    item |> Map.delete("output") |> failed(item["exitCode"], item["outputIndicatesFailure"])
  end

  defp turn_item_type(%{"type" => "file_change"} = item),
    do: item |> Map.drop(@dropped["file_change"]) |> has_diff(item["diffStr"])

  defp turn_item_type(%{"type" => "subagent"} = item) do
    Enum.reduce(@cut_keys, item, fn key, item ->
      if is_binary(item[key]), do: Map.put(item, key, cut(item[key])), else: item
    end)
  end

  defp turn_item_type(%{"type" => "dynamic_tool"} = item) do
    item = attach_images(item)

    item =
      if Map.has_key?(item, "input"),
        do: %{item | "input" => summarize(item["input"])},
        else: item

    case compact_output(item["output"]) do
      nil -> Map.delete(item, "output")
      output -> Map.put(item, "output", output)
    end
  end

  defp turn_item_type(%{"type" => "checkpoint"} = item), do: changed_files(item)
  defp turn_item_type(item), do: item

  defp turn_item_patch("command_execution", patch, _was),
    do: patch |> drop(@dropped["command_execution"]) |> failed_patch()

  defp turn_item_patch("file_change", patch, _was),
    do: patch |> drop(@dropped["file_change"]) |> has_diff_patch(patch)

  # Appends are measured against the set they follow as stored, before it is cut:
  # a set past the limit leaves nothing to append to, and its cut form (which fits
  # the limit, marker included) would say otherwise. The sets are cut after.
  defp turn_item_patch("subagent", patch, was) do
    patch
    |> cut_appends(was)
    |> map_set(@cut_keys, &if(is_binary(&1), do: cut(&1), else: &1))
  end

  # A Codex MCP app item is a `dynamic_tool` that also carries the app's `mcpApp`.
  defp turn_item_patch("dynamic_tool", patch, was) do
    patch
    |> attach_images_patch()
    |> compact_output_patch(was)
    |> map_set(["input"], &summarize/1)
    |> map_set(["mcpApp"], &app_result_field/1)
  end

  defp turn_item_patch("checkpoint", patch, _was), do: changed_files_patch(patch)
  defp turn_item_patch(_type, patch, _was), do: map_set(patch, ["mcpApp"], &app_result_field/1)

  defp changed_files(%{"files" => files} = entity) when is_list(files) do
    case Enum.split(files, @max_files) do
      {_all, []} -> entity
      {sent, _rest} -> Map.merge(entity, %{"files" => sent, "filesTotal" => files_total(files)})
    end
  end

  defp changed_files(entity), do: entity

  # A list that fits carries no totals, so a patch that sets one, or unsets the list,
  # takes away those the client may hold for the list before it.
  defp changed_files_patch(%{"s" => %{"files" => _} = set} = patch) do
    set = changed_files(set)
    patch = %{patch | "s" => set}

    if is_map_key(set, "filesTotal") or patch["d"] == true,
      do: patch,
      else: unset(patch, "filesTotal")
  end

  defp changed_files_patch(%{"u" => unset} = patch),
    do: if("files" in unset, do: unset(patch, "filesTotal"), else: patch)

  defp changed_files_patch(patch), do: patch

  defp files_total(files) do
    sum = fn key -> files |> Enum.map(&(&1[key] || 0)) |> Enum.sum() end

    %{
      "count" => length(files),
      "additions" => sum.("additions"),
      "deletions" => sum.("deletions")
    }
  end

  # A call was written whole once it ended, its images with it, so the patch that sets
  # them has all there are.
  defp attach_images_patch(%{"s" => %{} = set} = patch), do: %{patch | "s" => attach_images(set)}
  defp attach_images_patch(patch), do: patch

  defp attach_images(%{"attachments" => [_ | _]} = item), do: item

  defp attach_images(item) do
    case saved_images(item["output"]) ++ saved_images(item["images"]) do
      [] -> item
      images -> Map.put(item, "attachments", images)
    end
  end

  # An image Codex made has a path and no id: it is a message's, not the call's.
  defp saved_images(blocks) when is_list(blocks),
    do: for(%{"type" => "image", "id" => id} = image <- blocks, is_binary(id), do: image)

  defp saved_images(_blocks), do: []

  # The output a patch leaves the tool with, set or grown, goes as its compact form:
  # set when there is one, unset when the result names nothing.
  defp compact_output_patch(patch, was) do
    set? = is_map_key(Map.get(patch, "s", %{}), "output")
    appended = get_in(patch, ["a", "output"])

    if set? or is_binary(appended) do
      output = if set?, do: patch["s"]["output"], else: held(patch, "output", was)
      output = grown(output, appended)
      patch = patch |> drop(["output"]) |> keep("output")

      case compact_output(output) do
        nil -> unset(patch, "output")
        compact -> set(patch, "output", compact)
      end
    else
      patch
    end
  end

  # A text grown past what `compact_output/1` reads names nothing, however it grows,
  # so it is not built: each append to a long streamed output would copy it whole.
  defp grown(output, appended) when is_binary(output) and is_binary(appended) do
    if byte_size(output) + byte_size(appended) > @max_dynamic,
      do: :unread,
      else: output <> appended
  end

  defp grown(output, _appended), do: output

  defp app_result_field(%{"toolResult" => _} = app),
    do: app_result(%{"mcpApp" => app}) |> Map.fetch!("mcpApp")

  defp app_result_field(app), do: app

  # The client holds a subagent's text cut, as a snapshot has it. An append that keeps
  # the text under the limit goes through; one that takes it past is the cut text,
  # sent as a set; one to text already past it adds nothing, as the cut text is the
  # same first bytes whatever follows. The text appended to is the one the rest of
  # the patch leaves, as `HalC2.Patch.apply/2` has it: a delete or an unset empties
  # it, a set (still as stored here, cut after this) replaces it.
  defp cut_appends(%{"a" => appended} = patch, was) when is_map(appended) do
    Enum.reduce(appended, patch, fn
      {key, suffix}, patch when key in @cut_keys and is_binary(suffix) ->
        held = held(patch, key, was)
        size = byte_size(held)

        cond do
          size + byte_size(suffix) <= @max_detail ->
            patch

          size > @max_detail ->
            unappend(patch, key)

          # Only the bytes that take the text one past the limit decide its cut.
          true ->
            suffix = binary_part(suffix, 0, @max_detail - size + 1)
            patch |> unappend(key) |> keep(key) |> set(key, cut(held <> suffix))
        end

      _other, patch ->
        patch
    end)
  end

  defp cut_appends(patch, _was), do: patch

  defp held(patch, key, was) do
    held =
      cond do
        key in Map.get(patch, "u", []) -> nil
        is_map_key(Map.get(patch, "s", %{}), key) -> patch["s"][key]
        patch["d"] == true or was == nil -> nil
        true -> was[key]
      end

    if is_binary(held), do: held, else: ""
  end

  # Unsets apply after sets, so an append turned into a set must not be unset too.
  defp keep(%{"u" => unset} = patch, key) do
    case List.delete(unset, key) do
      [] -> Map.delete(patch, "u")
      unset -> %{patch | "u" => unset}
    end
  end

  defp keep(patch, _key), do: patch

  defp unappend(patch, key) do
    patch = Map.update!(patch, "a", &Map.delete(&1, key))
    if patch["a"] == %{}, do: Map.delete(patch, "a"), else: patch
  end

  defp text_size(text) when is_binary(text), do: byte_size(text)
  defp text_size(_text), do: 0

  # A command that failed says so without its output. A reported exit code
  # of 0 settles it, whatever its text was flagged for.
  defp failed(item, 0, _flagged), do: Map.delete(item, "outputIndicatesFailure")

  defp failed(item, exit_code, flagged) do
    if flagged == true or (is_integer(exit_code) and exit_code != 0),
      do: Map.put(item, "outputIndicatesFailure", true),
      else: item
  end

  defp failed_patch(%{"s" => %{"exitCode" => code}} = patch) when is_integer(code) and code != 0,
    do: set(patch, "outputIndicatesFailure", true)

  defp failed_patch(patch), do: patch

  defp has_diff(item, diff),
    do: if(FileDiff.diff?(diff), do: Map.put(item, "hasDiff", true), else: item)

  # An append to a stored diff leaves it one. Only one that is a diff by itself, as it
  # grows an empty text, says something new.
  defp has_diff_patch(patch, stored) do
    set = Map.get(stored, "s", %{})
    grown = get_in(stored, ["a", "diffStr"]) || ""

    cond do
      FileDiff.diff?((set["diffStr"] || "") <> grown) -> set(patch, "hasDiff", true)
      "diffStr" in Map.get(stored, "u", []) -> unset(patch, "hasDiff")
      is_map_key(set, "diffStr") and not is_map_key(set, "type") -> unset(patch, "hasDiff")
      true -> patch
    end
  end

  defp handoff(handoff),
    do: handoff |> Map.drop(~w(history delivery)) |> Map.put("summaryText", "")

  # --- values ----------------------------------------------------------------------

  defp cut(text) when byte_size(text) <= @max_detail, do: text

  # The marker is part of the limit, so cut text fits it whole and cutting it
  # again (a snapshot of what a live client already holds) changes nothing.
  defp cut(text) do
    prefix = binary_part(text, 0, @max_detail - byte_size(@truncated))
    # Never end mid-character.
    prefix = String.replace_invalid(prefix, "") |> String.trim_trailing(<<0xFFFD::utf8>>)
    prefix <> @truncated
  end

  # A value past the limit becomes the first line of it, marked as cut.
  defp summarize(value) do
    json = if is_binary(value), do: value, else: JSON.encode!(value)

    if byte_size(json) <= @max_dynamic do
      value
    else
      line =
        json
        |> String.trim_leading()
        |> String.split("\n", parts: 2)
        |> hd()
        |> String.slice(0, 160)

      %{"summary" => if(line == "", do: "Large tool output", else: line), "truncated" => true}
    end
  end

  # What the clients read of a provider-defined tool's output (summary.rs and the TUI's
  # halC2Tools.ts, after upstream's compactDynamicToolOutput): whether it failed and the
  # ids its result named, read through a JSON text, content blocks or an MCP result's
  # `structuredContent`. Nil when it names nothing. A result too big or deep to read
  # within the budget keeps only whether it failed.
  @id_keys ~w(threadId messageId taskId scheduledTaskId attachmentId queuedRunId requestId
              projectId id cwd worktreePath)
  @max_id 1_024
  @max_threads 100
  @max_compact 8_192

  defp compact_output(nil), do: nil
  defp compact_output(:unread), do: nil

  defp compact_output(value) do
    {failed, data, budget} =
      read_result(value, %{bytes: @max_dynamic, nodes: 128, over: false}, 0)

    output = if failed, do: %{"isError" => true}, else: %{}
    output = if is_map(data) and not budget.over, do: Map.merge(output, named(data)), else: output

    output =
      if byte_size(JSON.encode!(output)) > @max_compact,
        do: Map.drop(output, ~w(threads threadId status)),
        else: output

    if output == %{}, do: nil, else: output
  end

  defp read_result(_value, budget, depth) when depth > 4 or budget.nodes <= 0,
    do: {false, nil, %{budget | over: true}}

  defp read_result(value, budget, depth),
    do: read(value, %{budget | nodes: budget.nodes - 1}, depth)

  defp read(text, budget, _depth) when is_binary(text) and byte_size(text) > budget.bytes,
    do: {false, nil, %{budget | over: true}}

  defp read(text, budget, depth) when is_binary(text) do
    budget = %{budget | bytes: budget.bytes - byte_size(text)}

    case JSON.decode(text) do
      {:ok, parsed} when is_map(parsed) or is_list(parsed) ->
        read_result(parsed, budget, depth + 1)

      _ ->
        {false, nil, budget}
    end
  end

  defp read(blocks, budget, _depth) when is_list(blocks) and length(blocks) > 32,
    do: {false, nil, %{budget | over: true}}

  defp read(blocks, budget, depth) when is_list(blocks) do
    Enum.reduce_while(blocks, {false, nil, budget}, fn block, {failed, data, budget} ->
      {block_failed, block_data, budget} = read_result(block_text(block), budget, depth + 1)
      acc = {failed or block_failed, data || block_data, budget}
      if budget.over, do: {:halt, acc}, else: {:cont, acc}
    end)
  end

  defp read(%{} = record, budget, depth) do
    failed =
      record["isError"] == true or record["is_error"] == true or record["error"] != nil or
        (is_binary(record["_tag"]) and String.ends_with?(record["_tag"], ["Error", "Failure"]))

    case record["structuredContent"] || record["content"] do
      nil ->
        {failed, record, budget}

      content ->
        {nested_failed, data, budget} = read_result(content, budget, depth + 1)
        {failed or nested_failed, data, budget}
    end
  end

  defp read(_value, budget, _depth), do: {false, nil, budget}

  defp block_text(%{"text" => %{"text" => text}}), do: text
  defp block_text(%{"text" => text}), do: text
  defp block_text(%{"content" => %{"text" => text}}), do: text
  defp block_text(_block), do: nil

  defp named(data) do
    output =
      for key <- @id_keys, id = bounded_id(data[key]), into: %{}, do: {key, id}

    output =
      if data["status"] == "rolled_back",
        do: Map.put(output, "status", "rolled_back"),
        else: output

    output =
      case data["thread"] do
        %{"threadId" => id} ->
          if bounded_id(id), do: Map.put(output, "thread", %{"threadId" => id}), else: output

        _ ->
          output
      end

    case data["threads"] do
      threads when is_list(threads) ->
        case created(threads) do
          # A partial list, or a top-level id beside one, would miscount what was created.
          nil -> Map.drop(output, ~w(threadId status))
          threads -> Map.put(output, "threads", threads)
        end

      _ ->
        output
    end
  end

  defp created(threads) when length(threads) > @max_threads, do: nil

  defp created(threads) do
    Enum.reduce_while(threads, [], fn
      %{} = entry, acc ->
        id = bounded_id(entry["threadId"])
        rolled_back? = entry["status"] == "rolled_back"

        thread =
          %{}
          |> then(&if id, do: Map.put(&1, "threadId", id), else: &1)
          |> then(&if rolled_back?, do: Map.put(&1, "status", "rolled_back"), else: &1)

        if thread == %{}, do: {:halt, nil}, else: {:cont, [thread | acc]}

      _entry, _acc ->
        {:halt, nil}
    end)
    |> then(&(&1 && Enum.reverse(&1)))
  end

  defp bounded_id(id) when is_binary(id) and byte_size(id) <= @max_id,
    do: if(String.trim(id) == "", do: nil, else: id)

  defp bounded_id(_id), do: nil

  # --- patches -----------------------------------------------------------------------

  defp drop(patch, keys) do
    patch
    |> Map.update("s", nil, &Map.drop(&1, keys))
    |> Map.update("a", nil, &Map.drop(&1, keys))
    |> Map.reject(fn {key, value} -> key in ["s", "a"] and value in [nil, %{}] end)
  end

  defp set(patch, key, value),
    do: Map.update(patch, "s", %{key => value}, &Map.put(&1, key, value))

  defp unset(patch, key), do: Map.update(patch, "u", [key], &Enum.uniq([key | &1]))

  defp map_set(%{"s" => set} = patch, keys, fun) do
    %{
      patch
      | "s" =>
          Map.new(set, fn {key, value} -> {key, if(key in keys, do: fun.(value), else: value)} end)
    }
  end

  defp map_set(patch, _keys, _fun), do: patch

  defp nonempty(patch) when map_size(patch) == 0, do: nil
  defp nonempty(patch), do: patch
end

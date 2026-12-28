defmodule HalC2.Codex.Permissions do
  @moduledoc """
  Codex's `item/permissions/requestApproval`: an agent asking for more than its sandbox
  allows, the network or files (`PermissionsRequestApprovalParams` and `…Response` in
  Codex's `app-server-protocol/src/protocol/v2/permissions.rs`, read at rust-v0.166.0).

  The answer is the access granted, not a decision. Only what the approval told the user
  is granted: `read/1` makes the text and the grant from one reading of the request, and
  leaves out of both a part it does not understand or cannot show, which the text says.

  A grant is for the turn. Codex would keep one for the session until the session ends,
  in whatever access mode the user moves the thread to, and nothing takes it back.
  """

  # What the approval's card has room for. Its reason is never cut, but a longer one
  # pushes its own top off the window.
  @shown_lines 20
  @shown_length 2_000

  @type grant :: map

  @doc """
  The request's `permissions` as an approval: its `kind` (a `ProviderRequestKind`), the
  `text` that says what approving allows, and that access as the `grant` for `answer/2`.
  """
  @spec read(term) :: %{kind: String.t(), text: String.t(), grant: grant}
  def read(permissions) do
    permissions = if is_map(permissions), do: permissions, else: %{}

    parts =
      for {name, asked} <- Enum.sort_by(permissions, &(elem(&1, 0) != "network")),
          asked != nil,
          do: {name, part(name, asked)}

    lines = for {_, {:ok, _, lines}} <- parts, line <- lines, do: "- " <> line
    refused = for {name, {:error, why}} <- parts, do: refusal(name, why)

    allowed =
      cond do
        lines != [] -> ["Approving allows this until the turn ends:" | lines]
        refused != [] -> ["Approving allows nothing."]
        true -> ["Approving allows nothing: Codex named no access it wants."]
      end

    %{
      kind: kind(parts),
      text: Enum.join(allowed ++ refused, "\n"),
      grant: for({name, {:ok, granted, [_ | _]}} <- parts, into: %{}, do: {name, granted})
    }
  end

  @doc """
  The decisions the approval offers: none for longer than the turn, which is all a grant
  lasts.
  """
  @spec options :: [map]
  def options do
    [
      %{"decision" => "cancel", "label" => "Cancel"},
      %{"decision" => "decline", "label" => "Decline"},
      %{"decision" => "accept", "label" => "Approve"}
    ]
  end

  @doc """
  What Codex is told for a `ProviderApprovalDecision`: the `grant` when it accepts, for
  however long, and nothing otherwise.
  """
  @spec answer(grant, String.t()) :: map
  def answer(grant, decision) when decision in ["accept", "acceptForSession", "acceptAlways"],
    do: %{"permissions" => grant, "scope" => "turn"}

  def answer(_grant, _decision), do: %{"permissions" => %{}, "scope" => "turn"}

  # A part of the request: what to grant and the lines that say so, or why neither.
  defp part("network", %{"enabled" => enabled} = network)
       when map_size(network) == 1 and enabled in [true, false, nil],
       do: {:ok, network, if(enabled, do: ["use the network"], else: [])}

  defp part("network", network) when network == %{}, do: {:ok, network, []}

  # Understood whole or not at all: an entry left out could be the one that narrows another.
  defp part("fileSystem", %{} = files) do
    with [] <- Map.keys(files) -- ~w(entries read write globScanMaxDepth),
         {:ok, granted, entries} <- entries(files),
         {:ok, depth} <- depth(files["globScanMaxDepth"]),
         lines when is_list(lines) <- lines(entries) do
      shown = lines ++ for n <- depth, do: "patterns are looked for #{folders(n)} deep"

      cond do
        lines == [] -> {:ok, %{}, []}
        fits?(shown) -> {:ok, Map.merge(granted, Map.take(files, ["globScanMaxDepth"])), shown}
        true -> {:error, {:too_long, length(entries)}}
      end
    else
      _ -> {:error, :unknown}
    end
  end

  defp part(_name, _asked), do: {:error, :unknown}

  # Codex reads `entries` when the request has them, and its older `read` and `write`
  # lists only when it does not.
  defp entries(%{"entries" => entries}) when is_list(entries),
    do: {:ok, %{"entries" => entries}, entries}

  defp entries(%{"entries" => entries}) when entries != nil, do: :error

  defp entries(files) do
    granted = files |> Map.take(~w(read write)) |> Map.reject(&(elem(&1, 1) == nil))

    if Enum.all?(granted, fn {_, paths} -> is_list(paths) end) do
      entries =
        for {access, paths} <- granted, path <- paths do
          %{"access" => access, "path" => %{"type" => "path", "path" => path}}
        end

      {:ok, granted, entries}
    else
      :error
    end
  end

  defp depth(nil), do: {:ok, []}
  defp depth(n) when is_integer(n) and n > 0, do: {:ok, [n]}
  defp depth(_n), do: :error

  defp folders(1), do: "1 folder"
  defp folders(n), do: "#{n} folders"

  defp lines(entries) do
    lines = Enum.map(entries, &line/1)
    if nil in lines, do: :error, else: lines
  end

  defp line(%{"access" => access, "path" => path} = entry) when map_size(entry) == 2 do
    with verb when verb != nil <- verb(access), where when where != nil <- where(path) do
      "#{verb} #{where}"
    end
  end

  defp line(_entry), do: nil

  # Codex lets an agent read what it may write.
  defp verb("read"), do: "read"
  defp verb("write"), do: "read and write"
  defp verb("deny"), do: "no access to"
  defp verb(_access), do: nil

  defp where(%{"type" => "path", "path" => path} = at)
       when map_size(at) == 2 and is_binary(path) and path != "",
       do: printed(path)

  defp where(%{"type" => "glob_pattern", "pattern" => pattern} = at)
       when map_size(at) == 2 and is_binary(pattern) and pattern != "",
       do: "files matching " <> printed(pattern)

  defp where(%{"type" => "special", "value" => %{"kind" => kind} = value} = at)
       when map_size(at) == 2 do
    case {kind, Map.delete(value, "kind")} do
      {"root", rest} when rest == %{} -> "every file on the machine"
      {"minimal", rest} when rest == %{} -> "the system files that programs need"
      {"tmpdir", rest} when rest == %{} -> "the folder for temporary files"
      {"slash_tmp", rest} when rest == %{} -> "/tmp"
      {"project_roots", rest} -> in_project(rest)
      {"current_working_directory", rest} -> in_project(rest)
      _ -> nil
    end
  end

  defp where(_path), do: nil

  defp in_project(rest) when rest in [%{}, %{"subpath" => nil}], do: "the project's folder"

  defp in_project(%{"subpath" => path} = rest)
       when map_size(rest) == 1 and is_binary(path) and path != "",
       do: "#{printed(path)} in the project's folder"

  defp in_project(_rest), do: nil

  # A name with a line break or an invisible character in it cannot pass for another line,
  # or for another name.
  defp printed(text) do
    Regex.replace(~r/[\p{C}\p{Zl}\p{Zp}]/u, text, fn <<char::utf8>> ->
      "\\u{" <> Integer.to_string(char, 16) <> "}"
    end)
  end

  defp fits?(lines),
    do: length(lines) <= @shown_lines and String.length(Enum.join(lines, "\n")) <= @shown_length

  defp refusal(name, :unknown) do
    "HAL-C2 does not understand the \"#{printed(name)}\" part of this request, so approving does not allow it."
  end

  defp refusal(_name, {:too_long, count}) do
    "The request names #{count} files and folders, more than fits here, so approving does not allow them."
  end

  # Writing files is a file change and reading them a file read; anything else, a plain
  # permission.
  defp kind(parts) do
    accesses =
      for {"fileSystem", {:ok, granted, _}} <- parts, {:ok, _, entries} = entries(granted) do
        for entry <- entries, do: entry["access"]
      end

    accesses = List.flatten(accesses)

    cond do
      "write" in accesses -> "file-change"
      "read" in accesses -> "file-read"
      true -> "permission"
    end
  end
end

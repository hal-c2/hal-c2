defmodule HalC2Plugins.LjosStudio.Design do
  @moduledoc """
  What the Studio page reads straight from a project's folder, without Studio:
  the tokens its `DESIGN.md` lists, and the exports Studio wrote below `build/`.

  `tokens/1` reads the markdown tables of `DESIGN.md` (Studio writes its token
  tables there; an author may add more): each row that names a token in
  backticks is one token, under the heading the table sits below. `exports/1`
  reads the manifest Studio writes beside each export (`ljos-bundle.json`,
  `ljos-site.json`, `ljos-deck.json`), newest first.
  """

  @manifests ~w(ljos-deck.json ljos-site.json ljos-bundle.json)
  # Columns that say where a value comes from rather than what it is.
  @skipped ["source", "css variable", "css variables"]
  @max_tokens 300
  @max_exports 10
  # A manifest lists every file of a bundle; one larger than this is not read.
  @max_manifest 4_000_000

  @doc """
  The tokens of `root`'s `DESIGN.md`: `%{"file" => "DESIGN.md", "tokensCss" =>
  boolean, "groups" => [%{"group", "tokens" => [%{"name", "values" => [%{"label",
  "value"}]}]}], "more" => boolean}`, or nil when it has none. `more` says the
  list stopped short.
  """
  def tokens(root) do
    case File.read(Path.join(root, "DESIGN.md")) do
      {:ok, text} ->
        {groups, count} = parse(text)

        %{
          "file" => "DESIGN.md",
          "tokensCss" => File.regular?(Path.join(root, "tokens.css")),
          "groups" => groups,
          "more" => count > @max_tokens
        }

      {:error, _} ->
        nil
    end
  end

  @doc "The token tables of a `DESIGN.md` text, and how many tokens it has in all."
  def parse(text) do
    {groups, _heading, _header, count} =
      text
      |> String.split(["\r\n", "\n"])
      |> Enum.reduce({[], nil, nil, 0}, &line/2)

    groups =
      groups
      |> Enum.reverse()
      |> Enum.map(fn {group, tokens} -> %{"group" => group, "tokens" => Enum.reverse(tokens)} end)
      |> Enum.reject(&(&1["tokens"] == []))

    {groups, count}
  end

  defp line(line, {groups, heading, header, count}) do
    trimmed = String.trim(line)

    cond do
      String.starts_with?(trimmed, "#") ->
        {groups, trimmed |> String.trim_leading("#") |> String.trim(), nil, count}

      String.starts_with?(trimmed, "|") ->
        cells = cells(trimmed)

        cond do
          header == nil -> {groups, heading, cells, count}
          Enum.all?(cells, &Regex.match?(~r/^:?-{3,}:?$/, &1)) -> {groups, heading, header, count}
          true -> row(cells, {groups, heading, header, count})
        end

      true ->
        {groups, heading, nil, count}
    end
  end

  defp row(cells, {groups, heading, header, count}) do
    case Enum.find_index(cells, &code?/1) do
      nil ->
        {groups, heading, header, count}

      _at when count >= @max_tokens ->
        {groups, heading, header, count + 1}

      at ->
        token = %{"name" => uncode(Enum.at(cells, at)), "values" => values(header, cells, at)}
        {add(groups, heading || "Tokens", token), heading, header, count + 1}
    end
  end

  defp values(header, cells, at) do
    for {{label, value}, i} <- Enum.with_index(Enum.zip(header, cells)),
        i != at,
        String.downcase(label) not in @skipped,
        value = uncode(value),
        value != "",
        do: %{"label" => label, "value" => value}
  end

  defp add([{heading, tokens} | rest], heading, token), do: [{heading, [token | tokens]} | rest]
  defp add(groups, heading, token), do: [{heading, [token]} | groups]

  defp cells(row) do
    row
    |> String.trim()
    |> String.trim_leading("|")
    |> String.trim_trailing("|")
    |> String.split("|")
    |> Enum.map(&String.trim/1)
  end

  defp code?(cell), do: Regex.match?(~r/^`[^`]+`$/, cell)
  defp uncode(cell), do: cell |> String.trim() |> String.trim("`")

  @doc """
  The exports below `root`'s `build/`, newest first: `%{"target", "path" (from the
  project), "entry", "at" (milliseconds since the epoch), "files", "deck" (the deck's
  file, for `pdf`/`pptx`), "slides"}`. Manifests are read newest first until ten
  are valid, so a project with many export folders costs a `stat` for each of the
  rest, and a broken manifest gives its place to the next older one.
  """
  def exports(root) do
    build = Path.join(root, "build")

    case File.ls(build) do
      {:ok, names} ->
        names
        |> Enum.flat_map(&manifest(Path.join(build, &1)))
        |> Enum.sort_by(&elem(&1, 2), :desc)
        |> Stream.flat_map(&export(root, &1))
        |> Enum.take(@max_exports)

      {:error, _} ->
        []
    end
  end

  # The export folder's manifest and its modification time, when it has one small
  # enough to read.
  defp manifest(dir) do
    with manifest when is_binary(manifest) <-
           Enum.find(Enum.map(@manifests, &Path.join(dir, &1)), &File.regular?/1),
         {:ok, %File.Stat{size: size, mtime: mtime}} when size <= @max_manifest <-
           File.stat(manifest, time: :posix) do
      [{dir, manifest, mtime}]
    else
      _ -> []
    end
  end

  defp export(root, {dir, manifest, mtime}) do
    with {:ok, text} <- File.read(manifest),
         {:ok, %{} = json} <- JSON.decode(text) do
      files = List.wrap(json["files"])
      deck? = json["format"] == "ljos-deck"

      [
        %{
          "target" => json["target"] || Path.basename(dir),
          "path" => Path.relative_to(dir, root),
          "entry" => json["entry"],
          "at" => mtime * 1000,
          "files" => length(files),
          "deck" => if(deck?, do: files |> List.first() |> deck_file()),
          "slides" => if(deck?, do: length(List.wrap(json["slides"])))
        }
      ]
    else
      _ -> []
    end
  end

  defp deck_file(%{"path" => path}) when is_binary(path), do: path
  defp deck_file(_), do: nil
end

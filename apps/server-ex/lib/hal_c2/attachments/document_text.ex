defmodule HalC2.Attachments.DocumentText do
  @moduledoc """
  What an attached document says, kept as text beside it (`<file>.txt`) so an agent
  that cannot read a docx, xlsx, pptx, odt, ods, odp, rtf, epub or ipynb reads that
  instead (upstream #21458). `HalC2.Attachments.prompt_text/2` names both files.

  A document is untrusted. It is read in a process of its own that the VM kills past
  256 MiB of memory, shared binaries included, or after 15 seconds. The file may be
  at most 16 MiB; an archive at most 2,048 entries, and the parts read at most 32 MiB
  expanded together, none past 200 times its packed size. XML is read with no entity
  declarations and no external entities, so it can neither expand nor reach out.
  Text past 1,000,000 characters, 10,000 table rows or notebook cells, 200,000 XML
  elements or 128 levels of nesting is cut there, with one notice. A document whose
  text cannot be read gets no text file and is attached as it is.
  """

  # Legacy .doc, .xls and .ppt (OLE compound files) are left out on purpose and reach the
  # agent as a path: no maintained reader fits the bounds below (#3524,
  # features/composer/attachments.feature).
  @extensions ~w(.docx .xlsx .pptx .odt .ods .odp .rtf .epub .ipynb)
  @max_input 16 * 1024 * 1024
  @max_expanded 32 * 1024 * 1024
  @max_entries 2048
  @max_chars 1_000_000
  @max_rows 10_000
  @max_columns 512
  @max_nodes 200_000
  @max_depth 128
  @timeout_ms 15_000
  @max_heap_words div(256 * 1024 * 1024, :erlang.system_info(:wordsize))
  @notice "[The rest of this document's text was left out: it is past the limits of what the agent is given.]"

  # Elements that hold no text a reader sees: properties (a paragraph's tab stops),
  # tracked deletions and moves, field codes, phonetic guides, scripts.
  @hidden ~w(pPr rPr tabs del delText moveFrom instrText rPh script style head binary-data
             annotation tracked-changes)
  @breaks ~w(br line-break cr)
  @headings ~w(h1 h2 h3 h4 h5 h6)
  # Explicit spaces, tabs and breaks in ODF and HTML, kept apart from the source's own
  # whitespace until a paragraph's whitespace is collapsed (`spaced/1`).
  @space "\uE000"
  @tab "\uE001"
  @break "\uE002"

  @doc """
  Where the text of the attachment at `path` is kept, read on the first ask; `nil`
  for a file that is not a document or whose text cannot be read.
  """
  # `path` is an attachment's own file (`HalC2.Attachments.path/1`); the text goes beside it.
  # sobelow_skip ["Traversal.FileModule"]
  def sidecar(path) when is_binary(path) do
    sidecar = path <> ".txt"

    cond do
      String.downcase(Path.extname(path)) not in @extensions ->
        nil

      File.regular?(sidecar) ->
        sidecar

      true ->
        part = "#{sidecar}.#{System.unique_integer([:positive])}.part"

        with {:ok, text} <- extract(path),
             :ok <- File.write(part, text),
             :ok <- File.rename(part, sidecar) do
          sidecar
        else
          _ ->
            File.rm(part)
            nil
        end
    end
  end

  def sidecar(_path), do: nil

  @doc "The text of the document at `path`, read in a bounded process: `{:ok, text}` or `:error`."
  def extract(path) do
    parent = self()
    tag = make_ref()

    heap = %{
      size: @max_heap_words,
      kill: true,
      error_logger: false,
      include_shared_binaries: true
    }

    {pid, monitor} =
      :erlang.spawn_opt(fn -> send(parent, {tag, read(path)}) end, [
        :monitor,
        max_heap_size: heap
      ])

    receive do
      {^tag, result} ->
        Process.demonitor(monitor, [:flush])
        result

      {:DOWN, ^monitor, :process, _, _} ->
        :error
    after
      @timeout_ms ->
        Process.exit(pid, :kill)
        Process.demonitor(monitor, [:flush])
        :error
    end
  end

  @doc """
  `parts` (strings, and `:cut` where a limit on the document's structure was reached)
  joined up to `max` characters (code points, which joining never changes the count
  of), then the notice once if anything was left out.
  """
  def cut(parts, max \\ @max_chars) do
    {text, _, cut?} =
      Enum.reduce_while(parts, {[], 0, false}, fn
        :cut, {text, n, _} ->
          {:halt, {text, n, true}}

        part, {text, n, _} ->
          chars = String.to_charlist(part)
          length = length(chars)

          if n + length > max,
            do: {:halt, {[text | List.to_string(Enum.take(chars, max - n))], max, true}},
            else: {:cont, {[text | part], n + length, false}}
      end)

    text = IO.iodata_to_binary(text)
    if cut?, do: text <> "\n\n" <> @notice, else: text
  end

  # `path` is the attachment's own file, given to `sidecar/1` or `extract/1`.
  # sobelow_skip ["Traversal.FileModule"]
  defp read(path) do
    with {:ok, %File.Stat{size: size}} when size <= @max_input <- File.stat(path),
         {:ok, bytes} <- File.read(path),
         {:ok, parts} <- parts(String.downcase(Path.extname(path)), bytes),
         text when text != "" <- cut(parts) do
      {:ok, text}
    else
      _ -> :error
    end
  rescue
    _ -> :error
  catch
    _, _ -> :error
  end

  defp parts(".rtf", "{\\rtf" <> _ = bytes), do: {:ok, [rtf(bytes)]}

  defp parts(".ipynb", bytes),
    do: with({:ok, book} <- HalC2.TextJSON.decode_file(bytes), do: notebook(book))

  defp parts(ext, bytes) when ext in ~w(.docx .xlsx .pptx .odt .ods .odp .epub) do
    with {:ok, files} <- archive(bytes), do: document(ext, files)
  end

  defp parts(_ext, _bytes), do: :error

  defp document(".docx", files),
    do: with({:ok, doc} <- xml(files["word/document.xml"]), do: {:ok, blocks(doc, :ooxml)})

  defp document(".xlsx", files), do: xlsx(files)

  defp document(".pptx", files) do
    slides =
      for {name, bytes} <- files,
          [_, n] <- [Regex.run(~r{^ppt/slides/slide(\d+)\.xml$}, name)],
          do: {String.to_integer(n), bytes}

    {:ok,
     slides
     |> Enum.sort()
     |> Stream.flat_map(fn {n, bytes} ->
       with {:ok, slide} <- xml(bytes),
            do: Stream.concat(["## Slide #{n}\n"], blocks(slide, :ooxml)),
            else: (_ -> [])
     end)}
  end

  defp document(".epub", files) do
    with {:ok, container} <- xml(files["META-INF/container.xml"]),
         [{_, %{"full-path" => opf_path}, _} | _] <- Enum.to_list(all(container, ["rootfile"])),
         {:ok, opf} <- xml(files[opf_path]) do
      hrefs = Map.new(all(opf, ["item"]), fn {_, a, _} -> {a["id"], a["href"]} end)
      dir = Path.dirname(opf_path)

      {:ok,
       Stream.flat_map(all(opf, ["itemref"]), fn {_, %{"idref" => id}, _} ->
         href = (hrefs[id] || "") |> String.split("#") |> hd() |> URI.decode()

         case xml(files[within(dir, href)]) do
           {:ok, page} -> blocks(page, :html)
           # A chapter that cannot be read leaves the others readable.
           _ -> ["[A part of this book could not be read.]\n"]
         end
       end)}
    end
  end

  # .odt, .ods, .odp
  defp document(_ext, files),
    do: with({:ok, doc} <- xml(files["content.xml"]), do: {:ok, blocks(doc, :odf)})

  # `href` from the folder `dir` of an archive, as the archive names it.
  defp within(dir, href) do
    (String.split(dir, "/") ++ String.split(href, "/"))
    |> Enum.reduce([], fn
      segment, path when segment in ["", "."] -> path
      "..", path -> Enum.drop(path, 1)
      segment, path -> [segment | path]
    end)
    |> Enum.reverse()
    |> Enum.join("/")
  end

  # --- archives ----------------------------------------------------------------------

  defp archive(bytes) do
    with {:ok, [_comment | entries]} when length(entries) <= @max_entries <- :zip.list_dir(bytes) do
      picked =
        for {:zip_file, name, info, _, _, packed} <- entries,
            String.match?(to_string(name), ~r/\.(xml|rels|xhtml|html?|opf)$/i),
            do: {name, elem(info, 1), packed}

      sizes = Enum.map(picked, &elem(&1, 1))

      # Sizes are what the archive claims; the process's memory limit holds a lying one.
      if Enum.all?(picked, fn {_, size, packed} -> size <= max(1024, packed * 200) end) and
           Enum.sum(sizes) <= @max_expanded do
        with {:ok, files} <-
               :zip.unzip(bytes, [:memory, file_list: Enum.map(picked, &elem(&1, 0))]),
             do: {:ok, Map.new(files, fn {name, data} -> {to_string(name), data} end)}
      else
        :error
      end
    else
      _ -> :error
    end
  end

  # --- XML ---------------------------------------------------------------------------

  # A tree of `{local_name, attributes, children}`, children being nodes and strings.
  # Elements past the limits are left out, and a `"cut"` element last says some were.
  defp xml(nil), do: :error

  defp xml(bytes) do
    state = %{stack: [{"root", %{}, []}], nodes: 0, skip: 0, cut: false}

    options = [
      :disallow_entities,
      external_entities: :none,
      fail_undeclared_ref: false,
      event_fun: &event/3,
      event_state: state
    ]

    case :xmerl_sax_parser.stream(bytes, options) do
      {:ok, %{stack: [{_, _, kids}], cut: cut}, _rest} ->
        {:ok, {"root", %{}, Enum.reverse(if cut, do: [{"cut", %{}, []} | kids], else: kids)}}

      _ ->
        :error
    end
  end

  defp event({:startElement, _, name, _, attrs}, _, %{stack: stack} = s) do
    if s.skip > 0 or s.nodes >= @max_nodes or length(stack) > @max_depth do
      %{s | skip: s.skip + 1, cut: true}
    else
      attrs = Map.new(attrs, fn {_, _, key, value} -> {to_string(key), to_string(value)} end)
      %{s | stack: [{to_string(name), attrs, []} | stack], nodes: s.nodes + 1}
    end
  end

  defp event({:endElement, _, _, _}, _, %{skip: skip} = s) when skip > 0,
    do: %{s | skip: skip - 1}

  defp event(
         {:endElement, _, _, _},
         _,
         %{stack: [{name, attrs, kids}, {up, up_attrs, siblings} | rest]} = s
       ),
       do: %{s | stack: [{up, up_attrs, [{name, attrs, Enum.reverse(kids)} | siblings]} | rest]}

  defp event({:characters, chars}, _, %{skip: 0, stack: [{name, attrs, kids} | rest]} = s),
    do: %{s | stack: [{name, attrs, [List.to_string(chars) | kids]} | rest]}

  defp event(_event, _location, s), do: s

  # The elements named `names` under `node`, not looking inside one that matches.
  defp all({_, _, kids}, names) do
    Stream.flat_map(kids, fn
      {name, _, _} = kid -> if name in names, do: [kid], else: all(kid, names)
      _text -> []
    end)
  end

  # --- what a document shows ---------------------------------------------------------

  # Paragraphs, each on its own line, tables a row per line with cells apart by tabs.
  defp blocks({_, _, kids}, f), do: Stream.flat_map(kids, &block(&1, f))

  defp block(text, f) when is_binary(text), do: if(f == :html, do: [spaced(text)], else: [])
  defp block({"cut", _, _}, _f), do: [:cut]
  defp block({name, _, _}, _f) when name in @hidden, do: []
  defp block({name, _, _}, _f) when name in @breaks, do: ["\n"]

  defp block({name, _, _} = node, f) when name in ["p", "h" | @headings],
    do: [line(node, f), "\n"]

  defp block({name, attrs, _} = node, f) when name in ["tbl", "table"] do
    heading = if attrs["name"], do: ["## #{attrs["name"]}\n"], else: []
    Stream.concat(heading, table(node, f))
  end

  defp block({"AlternateContent", _, kids}, f), do: Stream.flat_map(chosen(kids), &block(&1, f))

  defp block({"page", attrs, _} = node, f),
    do: Stream.concat(["## #{attrs["name"]}\n"], blocks(node, f))

  # An HTML box of words reads as a paragraph, one of paragraphs as those.
  defp block({name, _, kids} = node, f) when name in ~w(li div section dd dt blockquote) do
    if f == :html and not Enum.any?(kids, &block_level?/1),
      do: [line(node, f), "\n"],
      else: Stream.concat(blocks(node, f), ["\n"])
  end

  defp block(node, f), do: blocks(node, f)

  defp block_level?({name, _, _}),
    do: name in ~w(p div li ul ol dl table section blockquote pre) or name in @headings

  defp block_level?(_text), do: false

  # The text inside the element `node`, one line but for its explicit breaks.
  defp line({_, _, kids}, f) do
    text = kids |> Stream.flat_map(&inline(&1, f)) |> Enum.join()
    if f in [:odf, :html], do: spaced(text), else: text
  end

  defp inline(text, _f) when is_binary(text), do: [text]
  defp inline({"cut", _, _}, _f), do: []
  defp inline({name, _, _}, _f) when name in @hidden, do: []
  defp inline({"tab", _, _}, f), do: [if(f == :ooxml, do: "\t", else: @tab)]
  defp inline({name, _, _}, f) when name in @breaks, do: [if(f == :ooxml, do: "\n", else: @break)]
  defp inline({"noBreakHyphen", _, _}, _f), do: ["\u2011"]
  defp inline({"softHyphen", _, _}, _f), do: []

  defp inline({"s", %{"c" => c}, _}, :odf),
    do: [String.duplicate(@space, min(count(c), @max_chars + 1))]

  defp inline({"s", _, _}, :odf), do: [@space]
  defp inline({"AlternateContent", _, kids}, f), do: Stream.flat_map(chosen(kids), &inline(&1, f))
  # A paragraph inside a paragraph: a text box anchored in it.
  defp inline({"p", _, _} = node, :ooxml), do: [line(node, :ooxml), "\n"]

  defp inline({"p", _, kids}, f),
    do: Stream.concat(Stream.flat_map(kids, &inline(&1, f)), [@break])

  # OOXML's words are in its text elements; whitespace between other elements is layout.
  defp inline({name, _, kids}, f) do
    kids =
      if f == :ooxml and name not in ~w(t v f), do: Enum.reject(kids, &is_binary/1), else: kids

    Stream.flat_map(kids, &inline(&1, f))
  end

  # Word keeps a text box twice: in a Choice, and again in a Fallback for older readers.
  # The Fallback goes when a Choice holds text; text only it holds still reads.
  defp chosen(kids) do
    choice? = Enum.any?(kids, &(match?({"Choice", _, _}, &1) and text?(&1)))
    Enum.reject(kids, &(choice? and match?({"Fallback", _, _}, &1)))
  end

  defp text?(text) when is_binary(text), do: String.trim(text) != ""
  defp text?({name, _, kids}), do: name not in @hidden and Enum.any?(kids, &text?/1)

  # ODF and HTML whitespace: runs of the source's own whitespace read as one space,
  # none at a line's ends; the explicit spaces, tabs and breaks stay as written.
  defp spaced(text) do
    text
    |> String.replace(~r/[ \t\r\n]+/, " ")
    |> String.replace(~r/ ?#{@break} ?/u, @break)
    |> String.trim(" ")
    |> String.replace([@space, @tab, @break], fn
      @space -> " "
      @tab -> "\t"
      @break -> "\n"
    end)
  end

  defp count(value) do
    case Integer.parse(value || "1") do
      {n, ""} when n >= 1 -> n
      _ -> 1
    end
  end

  defp table(node, f) do
    node
    |> all(["tr", "table-row"])
    |> Stream.flat_map(fn {_, attrs, _} = row ->
      case row_text(row, f) do
        nil -> []
        text -> Stream.duplicate(text <> "\n", count(attrs["number-rows-repeated"]))
      end
    end)
    |> rows()
  end

  # The first @max_rows rows, then `:cut` if there are more.
  defp rows(lines),
    do:
      lines
      |> Stream.with_index()
      |> Stream.map(fn {l, i} -> if i < @max_rows, do: l, else: :cut end)

  defp row_text({_, _, kids}, f) do
    cells =
      for {name, attrs, _} = cell <- kids,
          name in ~w(tc table-cell covered-table-cell td th),
          text = cell_text(cell, f),
          _ <- 1..min(count(attrs["number-columns-repeated"]), @max_columns),
          do: text

    case cells |> Enum.take(@max_columns) |> Enum.reverse() |> Enum.drop_while(&(&1 == "")) do
      [] -> nil
      cells -> cells |> Enum.reverse() |> Enum.join("\t")
    end
  end

  defp cell_text({_, attrs, _} = cell, f) do
    text =
      cell
      |> blocks(f)
      |> Enum.reject(&(&1 == :cut))
      |> Enum.join()
      |> String.trim()
      |> String.replace("\n", " ")

    if text == "", do: odf_value(attrs), else: text
  end

  defp odf_value(%{"value-type" => "boolean"} = a), do: a["boolean-value"] || ""
  defp odf_value(%{"value-type" => "date"} = a), do: a["date-value"] || ""
  defp odf_value(%{"value-type" => "time"} = a), do: a["time-value"] || ""
  defp odf_value(%{"value-type" => "string"} = a), do: a["string-value"] || ""

  defp odf_value(%{"value-type" => "currency"} = a),
    do: String.trim("#{a["value"]} #{a["currency"]}")

  defp odf_value(a), do: a["value"] || ""

  # --- spreadsheets ------------------------------------------------------------------

  defp xlsx(files) do
    with {:ok, book} <- xml(files["xl/workbook.xml"]),
         {:ok, rels} <- xml(files["xl/_rels/workbook.xml.rels"]) do
      targets = Map.new(all(rels, ["Relationship"]), fn {_, a, _} -> {a["Id"], a["Target"]} end)

      shared =
        case xml(files["xl/sharedStrings.xml"]) do
          {:ok, doc} -> doc |> all(["si"]) |> Enum.map(&xlsx_string/1) |> List.to_tuple()
          :error -> {}
        end

      {:ok,
       Stream.flat_map(all(book, ["sheet"]), fn {_, a, _} ->
         target = targets[a["id"]] || ""

         path =
           if String.starts_with?(target, "/"),
             do: String.trim_leading(target, "/"),
             else: "xl/" <> target

         case xml(files[path]) do
           {:ok, sheet} ->
             sheet
             |> all(["row", "cut"])
             |> Stream.map(fn
               {"cut", _, _} -> :cut
               row -> xlsx_row(row, shared)
             end)
             |> rows()
             |> then(&Stream.concat(["## #{a["name"]}\n"], &1))

           :error ->
             []
         end
       end)}
    end
  end

  defp xlsx_row({_, _, kids}, shared) do
    cells =
      for {"c", a, _} = cell <- kids,
          column <- [column(a["r"])],
          is_nil(column) or column <= @max_columns,
          do: {column, xlsx_cell(cell, shared)}

    # A cell lands in its own column (`r`), after the empty ones before it.
    {line, _} =
      Enum.reduce(cells, {[], 1}, fn {column, text}, {line, at} ->
        column = max(column || at, at)
        tabs = if line == [], do: column - 1, else: column - at + 1
        {[line, String.duplicate("\t", tabs), text], column + 1}
      end)

    IO.iodata_to_binary(line) <> "\n"
  end

  defp column(ref) do
    case Regex.run(~r/^([A-Z]{1,3})\d*$/, ref || "") do
      [_, letters] -> letters |> String.to_charlist() |> Enum.reduce(0, &(&2 * 26 + &1 - ?A + 1))
      _ -> nil
    end
  end

  defp xlsx_cell({_, a, kids} = cell, shared) do
    value =
      Enum.find_value(kids, "", fn
        {"v", _, _} = v -> line(v, :ooxml)
        _ -> nil
      end)

    formula =
      Enum.find_value(kids, "", fn
        {"f", _, _} = v -> line(v, :ooxml)
        _ -> nil
      end)

    case a["t"] do
      "s" -> elem(shared, String.to_integer(String.trim(value)))
      "inlineStr" -> xlsx_string(cell)
      "b" -> if String.trim(value) == "1", do: "true", else: "false"
      _ when value == "" and formula != "" -> "=" <> formula
      _ -> value
    end
  end

  # OOXML writes a character it cannot hold as `_xHHHH_` and a literal one as
  # `_x005F_xHHHH_`, so each is decoded once, left to right.
  defp xlsx_string(node) do
    node
    |> line(:ooxml)
    |> then(
      &Regex.replace(~r/_x([0-9A-Fa-f]{4})_/, &1, fn _, hex ->
        <<String.to_integer(hex, 16)::utf8>>
      end)
    )
  end

  # --- notebooks ---------------------------------------------------------------------

  defp notebook(%{"cells" => cells}) when is_list(cells) do
    {:ok,
     cells
     |> Stream.with_index()
     |> Stream.flat_map(fn
       {_cell, i} when i >= @max_rows ->
         [:cut]

       {cell, i} when is_map(cell) ->
         kind = if cell["cell_type"] == "code", do: "code", else: "markdown"
         outputs = Enum.map(List.wrap(cell["outputs"]), &output/1)
         out = if outputs == [], do: [], else: ["\nOutput:\n" | outputs]
         ["## Cell #{i + 1} (#{kind})\n", lines(cell["source"]) | out] ++ ["\n\n"]

       _ ->
         []
     end)}
  end

  defp notebook(_book), do: :error

  defp output(%{"text" => text}), do: lines(text) <> "\n"
  defp output(%{"data" => %{"text/plain" => text}}), do: lines(text) <> "\n"

  defp output(%{"output_type" => "error"} = o),
    do:
      "#{lines(o["ename"])}: #{lines(o["evalue"])}\n" <>
        String.replace(lines(o["traceback"]), ~r/\e\[[0-9;]*m/, "") <> "\n"

  defp output(_output), do: ""

  defp lines(text) when is_binary(text), do: text
  defp lines(list) when is_list(list), do: list |> Enum.filter(&is_binary/1) |> Enum.join()
  defp lines(_other), do: ""

  # --- RTF ---------------------------------------------------------------------------

  # Groups whose words are not the document's text.
  @rtf_skip ~w(fonttbl colortbl stylesheet info pict object fldinst listtable listoverridetable
               rsidtbl generator themedata colorschememapping datastore latentstyles xmlnstbl
               header footer headerl headerr footerl footerr)
  @rtf_symbols %{
    "par" => "\n",
    "line" => "\n",
    "row" => "\n",
    "sect" => "\n",
    "page" => "\n",
    "tab" => "\t",
    "cell" => "\t",
    "emdash" => "—",
    "endash" => "–",
    "lquote" => "‘",
    "rquote" => "’",
    "ldblquote" => "“",
    "rdblquote" => "”",
    "bullet" => "•",
    "enspace" => "\u2002",
    "emspace" => "\u2003",
    "qmspace" => "\u2005",
    "zwj" => "\u200D",
    "zwnj" => "\u200C",
    "ltrmark" => "\u200E",
    "rtlmark" => "\u200F",
    "~" => "\u00A0",
    "_" => "\u2011",
    "-" => "",
    "\\" => "\\",
    "{" => "{",
    "}" => "}"
  }
  @rtf_token ~r/\\([a-z]{1,32})(-?\d{1,10})? ?|\\'([0-9a-f]{2})|\\(\r\n|\r|\n)|\\(.)|([{}])|[\r\n]+|([^\\{}\r\n]+)/si

  defp rtf(bytes) do
    start = %{skip: false, uc: 1, fallback: 0, group_start: false, stack: [], out: []}

    @rtf_token
    |> Regex.scan(bytes)
    # A match leaves out the groups after its last; each token is all seven.
    |> Enum.reduce(start, &rtf_token(&1 ++ List.duplicate("", 8 - length(&1)), &2))
    |> Map.fetch!(:out)
    |> Enum.reverse()
    |> IO.iodata_to_binary()
  end

  defp rtf_token([_, "", "", "", "", "", "{", ""], s),
    do: %{s | stack: [Map.take(s, [:skip, :uc]) | s.stack], group_start: true, fallback: 0}

  defp rtf_token([_, "", "", "", "", "", "}", ""], %{stack: [up | stack]} = s),
    do: Map.merge(%{s | stack: stack, group_start: false, fallback: 0}, up)

  defp rtf_token([_, "", "", "", "", "*" | _], %{group_start: true} = s), do: %{s | skip: true}
  defp rtf_token([_, "", "", "", newline | _], s) when newline != "", do: rtf_out(s, "\n")

  defp rtf_token([_, "", "", "", "", symbol | _], s) when symbol != "",
    do: rtf_word(s, symbol, "")

  defp rtf_token([_, "", "", hex | _], s) when hex != "",
    do: rtf_char(s, cp1252(String.to_integer(hex, 16)))

  defp rtf_token([_, word, arg | _], s) when word != "", do: rtf_word(s, word, arg)

  defp rtf_token([_, "", "", "", "", "", "", text], s) when text != "" do
    rtf_text(
      s,
      if(String.valid?(text), do: text, else: :unicode.characters_to_binary(text, :latin1))
    )
  end

  defp rtf_token(_token, s), do: %{s | group_start: false}

  defp rtf_word(%{group_start: true} = s, word, _arg) when word in @rtf_skip,
    do: %{s | skip: true}

  defp rtf_word(s, "uc", arg),
    do: %{
      s
      | uc: max(String.to_integer(if(arg == "", do: "1", else: arg)), 0),
        group_start: false
    }

  defp rtf_word(s, "u", arg) when arg != "" do
    code = String.to_integer(arg)
    code = if code < 0, do: code + 65_536, else: code

    s =
      rtf_out(
        s,
        if(code in 0..0x10FFFF and code not in 0xD800..0xDFFF, do: <<code::utf8>>, else: "")
      )

    %{s | fallback: s.uc}
  end

  defp rtf_word(s, word, _arg), do: rtf_out(s, Map.get(@rtf_symbols, word, ""))

  # A character after `\u` stands in for it in readers without Unicode.
  defp rtf_char(%{fallback: n} = s, _char) when n > 0,
    do: %{s | fallback: n - 1, group_start: false}

  defp rtf_char(s, char), do: rtf_out(s, char)

  defp rtf_text(%{fallback: n} = s, text) when n > 0 do
    case String.split_at(text, n) do
      {_, ""} -> %{s | fallback: max(n - String.length(text), 0), group_start: false}
      {_, rest} -> rtf_out(s, rest)
    end
  end

  defp rtf_text(s, text), do: rtf_out(s, text)

  # Windows' code page, which RTF's `\'hh` bytes are in unless it says otherwise.
  @cp1252 {0x20AC, 0x81, 0x201A, 0x192, 0x201E, 0x2026, 0x2020, 0x2021, 0x2C6, 0x2030, 0x160,
           0x2039, 0x152, 0x8D, 0x17D, 0x8F, 0x90, 0x2018, 0x2019, 0x201C, 0x201D, 0x2022, 0x2013,
           0x2014, 0x2DC, 0x2122, 0x161, 0x203A, 0x153, 0x9D, 0x17E, 0x178}
  defp cp1252(byte) when byte in 0x80..0x9F, do: <<elem(@cp1252, byte - 0x80)::utf8>>
  defp cp1252(byte), do: <<byte::utf8>>

  defp rtf_out(%{skip: true} = s, _text), do: %{s | group_start: false}
  defp rtf_out(s, text), do: %{s | out: [text | s.out], group_start: false, fallback: 0}
end

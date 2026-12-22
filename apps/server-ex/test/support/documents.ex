defmodule HalC2.Test.Documents do
  @moduledoc """
  Small office documents, e-books and notebooks as their bytes, for
  `HalC2.Attachments.DocumentText` and the attachment scenarios: the least each format
  needs to be read.
  """

  @w ~s(xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main" ) <>
       ~s(xmlns:mc="http://schemas.openxmlformats.org/markup-compatibility/2006")
  @odf ~s(xmlns:office="urn:oasis:names:tc:opendocument:xmlns:office:1.0" ) <>
         ~s(xmlns:text="urn:oasis:names:tc:opendocument:xmlns:text:1.0" ) <>
         ~s(xmlns:table="urn:oasis:names:tc:opendocument:xmlns:table:1.0" ) <>
         ~s(xmlns:draw="urn:oasis:names:tc:opendocument:xmlns:drawing:1.0")

  @doc "A zip of `{name, bytes}` entries."
  def zip(entries) do
    entries = Enum.map(entries, fn {name, bytes} -> {to_charlist(name), bytes} end)
    {:ok, {_, bytes}} = :zip.create(~c"document", entries, [:memory])
    bytes
  end

  @doc "A Word document whose body is the XML `body`."
  def docx(body),
    do: zip([{"word/document.xml", "<w:document #{@w}><w:body>#{body}</w:body></w:document>"}])

  @doc "A Word paragraph of `text`."
  def docx_paragraph(text), do: "<w:p><w:r><w:t xml:space=\"preserve\">#{text}</w:t></w:r></w:p>"

  @doc "A workbook of one sheet, \"Budget\", of the `<row>`s `rows`, with the shared `strings`."
  def xlsx(rows, strings \\ []) do
    zip([
      {"xl/workbook.xml",
       ~s(<workbook xmlns:r="urn:r"><sheets><sheet name="Budget" sheetId="1" r:id="rId1"/></sheets></workbook>)},
      {"xl/_rels/workbook.xml.rels",
       ~s(<Relationships><Relationship Id="rId1" Target="worksheets/sheet1.xml"/></Relationships>)},
      {"xl/sharedStrings.xml",
       "<sst>" <> Enum.map_join(strings, &"<si><t>#{&1}</t></si>") <> "</sst>"},
      {"xl/worksheets/sheet1.xml", "<worksheet><sheetData>#{rows}</sheetData></worksheet>"}
    ])
  end

  @doc "An OpenDocument file whose body is the XML `body`."
  def odf(body) do
    zip([
      {"content.xml",
       "<office:document-content #{@odf}><office:body>#{body}</office:body></office:document-content>"}
    ])
  end

  @doc "A presentation of one slide per text in `slides`."
  def pptx(slides) do
    slides
    |> Enum.with_index(1)
    |> Enum.map(fn {text, n} ->
      {"ppt/slides/slide#{n}.xml",
       ~s(<p:sld xmlns:p="urn:p" xmlns:a="urn:a"><p:cSld><p:spTree><p:sp><p:txBody><a:p><a:r><a:t>#{text}</a:t></a:r></a:p></p:txBody></p:sp></p:spTree></p:cSld></p:sld>)}
    end)
    |> zip()
  end

  @doc "An e-book of one chapter per `{file, html_body}` in `chapters`, read in their order."
  def epub(chapters) do
    items =
      Enum.map_join(Enum.with_index(chapters), fn {{file, _}, i} ->
        ~s(<item id="c#{i}" href="#{file}"/>)
      end)

    spine = Enum.map_join(0..(length(chapters) - 1)//1, &~s(<itemref idref="c#{&1}"/>))

    zip(
      [
        {"META-INF/container.xml",
         ~s(<container><rootfiles><rootfile full-path="OEBPS/content.opf"/></rootfiles></container>)},
        {"OEBPS/content.opf",
         "<package><manifest>#{items}</manifest><spine>#{spine}</spine></package>"}
      ] ++
        Enum.map(chapters, fn {file, body} ->
          {"OEBPS/" <> file,
           ~s(<html xmlns="http://www.w3.org/1999/xhtml"><head><title>T</title></head><body>#{body}</body></html>)}
        end)
    )
  end

  @doc "A notebook of the `{kind, source}` cells `cells`."
  def ipynb(cells) do
    JSON.encode!(%{
      "nbformat" => 4,
      "cells" =>
        Enum.map(cells, fn {kind, source} -> %{"cell_type" => kind, "source" => source} end)
    })
  end

  @doc "A document named like `name` (by its extension) that says `phrase`."
  def saying(name, phrase) do
    case Path.extname(name) do
      ".docx" ->
        docx(docx_paragraph(phrase))

      ".xlsx" ->
        xlsx(~s(<row r="1"><c r="A1" t="s"><v>0</v></c></row>), [phrase])

      ".pptx" ->
        pptx([phrase])

      ".odt" ->
        odf("<office:text><text:p>#{phrase}</text:p></office:text>")

      ".ods" ->
        odf(
          ~s(<office:spreadsheet><table:table table:name="S"><table:table-row><table:table-cell><text:p>#{phrase}</text:p></table:table-cell></table:table-row></table:table></office:spreadsheet>)
        )

      ".odp" ->
        odf(
          ~s(<office:presentation><draw:page draw:name="One"><draw:frame><draw:text-box><text:p>#{phrase}</text:p></draw:text-box></draw:frame></draw:page></office:presentation>)
        )

      ".rtf" ->
        "{\\rtf1\\ansi{\\fonttbl\\f0 Helvetica;}\\f0 #{phrase}\\par}"

      ".epub" ->
        epub([{"one.xhtml", "<p>#{phrase}</p>"}])

      ".ipynb" ->
        ipynb([{"markdown", [phrase]}])
    end
  end
end

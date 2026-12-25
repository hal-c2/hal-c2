defmodule HalC2.Attachments.DocumentTextTest do
  use ExUnit.Case, async: true

  alias HalC2.Attachments.DocumentText
  alias HalC2.Test.Documents

  @moduletag :tmp_dir

  @w ~s(xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main")

  defp file(dir, name, bytes) do
    path = Path.join(dir, name)
    File.write!(path, bytes)
    path
  end

  defp zip(dir, name, entries), do: file(dir, name, Documents.zip(entries))
  defp docx(dir, body), do: file(dir, "plan.docx", Documents.docx(body))
  defp odf(dir, name, body), do: file(dir, name, Documents.odf(body))

  defp text!(path) do
    {:ok, text} = DocumentText.extract(path)
    text
  end

  describe "Word" do
    test "reads each paragraph on its own line, and tables a row per line", %{tmp_dir: dir} do
      path =
        docx(dir, """
          <w:p>
            <w:r><w:t>Plan</w:t></w:r>
          </w:p>
          <w:tbl>
            <w:tr><w:tc><w:p><w:r><w:t>Fee</w:t></w:r></w:p></w:tc><w:tc><w:p><w:r><w:t>$700</w:t></w:r></w:p></w:tc></w:tr>
          </w:tbl>
          <w:p><w:r><w:t xml:space="preserve">Ship </w:t></w:r><w:r><w:t>it</w:t></w:r><w:r><w:tab/><w:t>now</w:t><w:br/><w:t>later</w:t></w:r></w:p>
        """)

      assert text!(path) == "Plan\nFee\t$700\nShip it\tnow\nlater\n"
    end

    test "leaves out tracked deletions, field codes and tab stops", %{tmp_dir: dir} do
      path =
        docx(dir, """
          <w:p><w:r><w:t xml:space="preserve">Fee </w:t></w:r><w:del><w:r><w:delText>$500</w:delText></w:r></w:del><w:ins><w:r><w:t>$700</w:t></w:r></w:ins></w:p>
          <w:p><w:hyperlink><w:r><w:t>Intro</w:t></w:r><w:r><w:fldChar w:fldCharType="begin"/></w:r><w:r><w:instrText xml:space="preserve"> PAGEREF _Toc1 \\h </w:instrText></w:r><w:r><w:fldChar w:fldCharType="separate"/></w:r><w:r><w:t xml:space="preserve"> 3</w:t></w:r><w:r><w:fldChar w:fldCharType="end"/></w:r></w:hyperlink></w:p>
          <w:p><w:pPr><w:tabs><w:tab w:val="left" w:pos="720"/></w:tabs></w:pPr><w:r><w:t>Fee $700</w:t></w:r></w:p>
        """)

      assert text!(path) == "Fee $700\nIntro 3\nFee $700\n"
    end

    test "reads a text box once, and text kept only for older readers", %{tmp_dir: dir} do
      box = fn text ->
        "<w:txbxContent><w:p><w:r><w:t>#{text}</w:t></w:r></w:p></w:txbxContent>"
      end

      path =
        docx(dir, """
          <w:p><w:r><mc:AlternateContent>
            <mc:Choice Requires="wps"><w:drawing>#{box.("Deadline moved to Friday")}</w:drawing></mc:Choice>
            <mc:Fallback><w:pict>#{box.("Deadline moved to Friday")}</w:pict></mc:Fallback>
          </mc:AlternateContent></w:r></w:p>
          <w:p><w:r><mc:AlternateContent>
            <mc:Choice Requires="wps"><w:drawing/></mc:Choice>
            <mc:Fallback><w:pict>#{box.("Only for older readers")}</w:pict></mc:Fallback>
          </mc:AlternateContent></w:r></w:p>
        """)

      text = text!(path)
      assert length(String.split(text, "Deadline moved to Friday")) == 2
      assert text =~ "Only for older readers"
    end

    test "keeps a non-breaking hyphen and drops a soft one", %{tmp_dir: dir} do
      path =
        docx(
          dir,
          "<w:p><w:r><w:t>non</w:t><w:noBreakHyphen/><w:t>stop</w:t><w:softHyphen/><w:t>s</w:t></w:r></w:p>"
        )

      assert text!(path) == "non‑stops\n"
    end
  end

  describe "Excel" do
    defp xlsx(dir, rows, strings), do: file(dir, "budget.xlsx", Documents.xlsx(rows, strings))

    test "reads each sheet a row per line, cells in their own columns", %{tmp_dir: dir} do
      path =
        xlsx(
          dir,
          """
          <row r="1"><c r="A1" t="s"><v>0</v></c><c r="B1"><v>5</v></c><c r="D1" t="b"><v>1</v></c><c r="E1" t="b"><v>0</v></c></row>
          <row r="2"><c r="B2" t="inlineStr"><is><t>inline</t></is></c><c r="C2"><f>SUM(B1:B1)</f></c></row>
          """,
          ["Item"]
        )

      assert text!(path) == "## Budget\nItem\t5\t\ttrue\tfalse\n\tinline\t=SUM(B1:B1)\n"
    end

    test "decodes escaped characters once", %{tmp_dir: dir} do
      path =
        xlsx(dir, ~s(<row r="1"><c r="A1" t="s"><v>0</v></c><c r="B1" t="s"><v>1</v></c></row>), [
          "_x005F_x000D_",
          "a_x0009_b"
        ])

      assert text!(path) == "## Budget\n_x000D_\ta\tb\n"
    end

    test "cuts a sheet past its rows, saying so once", %{tmp_dir: dir} do
      rows = Enum.map_join(1..10_050, &~s(<row r="#{&1}"><c r="A#{&1}"><v>#{&1}</v></c></row>))
      text = text!(xlsx(dir, rows, []))

      assert text =~ "\n10000\n\n\n[The rest of this document's text was left out"
      refute text =~ "10001"
      assert length(String.split(text, "was left out")) == 2
    end
  end

  test "reads PowerPoint slides in order", %{tmp_dir: dir} do
    slide = fn text ->
      ~s(<p:sld xmlns:p="p" xmlns:a="a"><p:cSld><p:spTree><p:sp><p:txBody><a:p><a:r><a:t>#{text}</a:t></a:r></a:p></p:txBody></p:sp></p:spTree></p:cSld></p:sld>)
    end

    path =
      zip(dir, "pitch.pptx", [
        {"ppt/slides/slide10.xml", slide.("Ten")},
        {"ppt/slides/slide2.xml", slide.("Two")},
        {"ppt/slides/_rels/slide2.xml.rels", "<Relationships/>"}
      ])

    assert text!(path) == "## Slide 2\nTwo\n## Slide 10\nTen\n"
  end

  describe "OpenDocument" do
    test "collapses the source's whitespace but keeps explicit spaces, tabs and breaks", %{
      tmp_dir: dir
    } do
      path =
        odf(dir, "minutes.odt", """
        <office:text>
          <text:h>Minutes</text:h>
          <text:p>Wide<text:s text:c="3"/>gap<text:tab/>tab</text:p>
          <text:list><text:list-item><text:p>Item</text:p></text:list-item></text:list>
        </office:text>
        """)

      assert text!(path) == "Minutes\nWide   gap\ttab\nItem\n"
    end

    test "reads a presentation's phrase split by indentation, and its line break", %{tmp_dir: dir} do
      path =
        odf(dir, "review.odp", """
        <office:presentation>
          <draw:page draw:name="Intro">
            <draw:frame><draw:text-box>
              <text:p>Quarterly
                review<text:line-break/>
                next steps</text:p>
            </draw:text-box></draw:frame>
          </draw:page>
        </office:presentation>
        """)

      assert text!(path) == "## Intro\nQuarterly review\nnext steps\n"
    end

    test "reads a spreadsheet's repeated cells and values", %{tmp_dir: dir} do
      path =
        odf(dir, "figures.ods", """
        <office:spreadsheet>
          <table:table table:name="Figures">
            <table:table-row>
              <table:table-cell office:value-type="boolean" office:boolean-value="true"/>
              <table:table-cell table:number-columns-repeated="2"><text:p>x</text:p></table:table-cell>
              <table:table-cell table:number-columns-repeated="1000000"/>
            </table:table-row>
            <table:table-row table:number-rows-repeated="1048000"><table:table-cell/></table:table-row>
            <table:table-row><table:table-cell office:value-type="float" office:value="4.5"/></table:table-row>
          </table:table>
        </office:spreadsheet>
        """)

      assert text!(path) == "## Figures\ntrue\tx\tx\n4.5\n"
    end
  end

  describe "RTF" do
    test "reads TextEdit's paragraphs, one break each whatever the line endings", %{tmp_dir: dir} do
      rtf =
        ~S"""
        {\rtf1\ansi\ansicpg1252\cocoartf2761
        {\fonttbl\f0\fswiss\fcharset0 Helvetica;}
        {\colortbl;\red255\green255\blue255;}
        {\*\expandedcolortbl;;}
        \pard\tx566\pardirnatural\partightenfactor0

        \f0\fs24 \cf0 Dear team,\
        The fee is now $700.\
        Caf\'e9 at \'93noon\'94.}
        """

      assert text!(file(dir, "letter.rtf", rtf)) ==
               "Dear team,\nThe fee is now $700.\nCafé at “noon”."

      crlf = String.replace(rtf, "\n", "\r\n")

      assert text!(file(dir, "crlf.rtf", crlf)) ==
               "Dear team,\nThe fee is now $700.\nCafé at “noon”."
    end

    test "keeps joiners, direction marks and Unicode with its fallback skipped", %{tmp_dir: dir} do
      rtf =
        "{\\rtf1\\ansi\\uc1 a\\zwj b\\zwnj c\\ltrmark d\\rtlmark e \\u8212?f\\par\\uc2\\u-3913??g{\\*\\unknown hidden}\\~h}"

      assert text!(file(dir, "marks.rtf", rtf)) == "a‍b‌c‎d‏e —f\ng h"
    end

    test "is not read without its header", %{tmp_dir: dir} do
      assert DocumentText.extract(file(dir, "plain.rtf", "Dear team")) == :error
    end
  end

  test "reads an e-book's chapters in reading order", %{tmp_dir: dir} do
    chapter = fn text ->
      ~s(<html xmlns="http://www.w3.org/1999/xhtml"><head><title>T</title></head><body><h1>#{text}</h1>\n  <div>Some <em>words</em>\n here</div><p>End</p></body></html>)
    end

    path =
      zip(dir, "handbook.epub", [
        {"mimetype", "application/epub+zip"},
        {"META-INF/container.xml",
         ~s(<container><rootfiles><rootfile full-path="OEBPS/content.opf"/></rootfiles></container>)},
        {"OEBPS/content.opf",
         ~s(<package><manifest><item id="a" href="text/one.xhtml"/><item id="b" href="text/two%20b.xhtml"/><item id="c" href="../missing.xhtml"/></manifest><spine><itemref idref="b"/><itemref idref="a"/><itemref idref="c"/></spine></package>)},
        {"OEBPS/text/one.xhtml", chapter.("One")},
        {"OEBPS/text/two b.xhtml", chapter.("Two")}
      ])

    assert text!(path) ==
             "Two\nSome words here\nEnd\nOne\nSome words here\nEnd\n[A part of this book could not be read.]\n"
  end

  test "reads a notebook's cells and outputs", %{tmp_dir: dir} do
    book = %{
      "cells" => [
        %{"cell_type" => "markdown", "source" => ["# Analysis\n", "Intro"]},
        %{
          "cell_type" => "code",
          "source" => "print(1)",
          "outputs" => [
            %{"output_type" => "stream", "text" => ["1\n"]},
            %{
              "output_type" => "error",
              "ename" => "E",
              "evalue" => "bad",
              "traceback" => ["\e[31mtrace\e[0m"]
            }
          ]
        }
      ]
    }

    json = JSON.encode!(book)

    assert text!(file(dir, "bom.ipynb", "\uFEFF" <> json)) ==
             text!(file(dir, "analysis.ipynb", json))

    assert text!(file(dir, "analysis.ipynb", json)) ==
             "## Cell 1 (markdown)\n# Analysis\nIntro\n\n## Cell 2 (code)\nprint(1)\nOutput:\n1\n\nE: bad\ntrace\n\n\n"
  end

  describe "an untrusted document" do
    test "that is damaged gets no text", %{tmp_dir: dir} do
      path = file(dir, "plan.docx", "PK\x03\x04 not really")
      assert DocumentText.sidecar(path) == nil
      refute File.exists?(path <> ".txt")
    end

    test "is not read when it is not a document", %{tmp_dir: dir} do
      assert DocumentText.sidecar(file(dir, "notes.txt", "hi")) == nil
      assert DocumentText.sidecar(file(dir, "id", "hi")) == nil
    end

    test "never reaches an external entity", %{tmp_dir: dir} do
      secret = file(dir, "secret", "the secret")

      path =
        zip(dir, "plan.docx", [
          {"word/document.xml",
           ~s(<?xml version="1.0"?><!DOCTYPE d [<!ENTITY e SYSTEM "file://#{secret}">]><w:document #{@w}><w:body><w:p><w:r><w:t>&e;</w:t></w:r></w:p></w:body></w:document>)}
        ])

      refute match?({:ok, "the secret" <> _}, DocumentText.extract(path))
    end

    test "with nested entities is not expanded", %{tmp_dir: dir} do
      lol =
        Enum.map_join(1..9, fn i ->
          ~s(<!ENTITY l#{i} "#{String.duplicate("&l#{i - 1};", 10)}">)
        end)

      path =
        zip(dir, "plan.docx", [
          {"word/document.xml",
           ~s(<?xml version="1.0"?><!DOCTYPE d [<!ENTITY l0 "lol">#{lol}]><w:document #{@w}><w:body><w:p><w:r><w:t>&l9;</w:t></w:r></w:p></w:body></w:document>)}
        ])

      assert DocumentText.extract(path) == :error
    end

    test "packed far smaller than it expands is not unpacked", %{tmp_dir: dir} do
      path =
        zip(dir, "plan.docx", [{"word/document.xml", String.duplicate(" ", 4 * 1024 * 1024)}])

      assert DocumentText.extract(path) == :error
    end

    test "nested past the limit is cut there, saying so", %{tmp_dir: dir} do
      deep =
        String.duplicate("<w:sdt>", 200) <>
          "<w:p><w:r><w:t>deep</w:t></w:r></w:p>" <> String.duplicate("</w:sdt>", 200)

      text = text!(docx(dir, "<w:p><w:r><w:t>shallow</w:t></w:r></w:p>" <> deep))

      assert text ==
               "shallow\n\n\n[The rest of this document's text was left out: it is past the limits of what the agent is given.]"
    end
  end

  test "keeps the text beside the document, read once", %{tmp_dir: dir} do
    path = docx(dir, "<w:p><w:r><w:t>Plan</w:t></w:r></w:p>")
    sidecar = DocumentText.sidecar(path)

    assert sidecar == path <> ".txt"
    assert File.read!(sidecar) == "Plan\n"

    File.write!(sidecar, "kept")
    assert DocumentText.sidecar(path) == sidecar
    assert File.read!(sidecar) == "kept"
    assert Path.wildcard(path <> ".txt.*") == []
  end

  test "cuts text past its limit with one notice" do
    assert DocumentText.cut(["abc", "def"], 4) == "abcd\n\n" <> notice()
    assert DocumentText.cut(["abc", :cut, "def"], 10) == "abc\n\n" <> notice()
    assert DocumentText.cut(["abc", "def"], 6) == "abcdef"
  end

  defp notice,
    do:
      "[The rest of this document's text was left out: it is past the limits of what the agent is given.]"
end

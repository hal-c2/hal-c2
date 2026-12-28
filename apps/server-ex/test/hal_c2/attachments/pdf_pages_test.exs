defmodule HalC2.Attachments.PdfPagesTest do
  use ExUnit.Case, async: true

  alias HalC2.Attachments.PdfPages
  alias HalC2.Test.Pdf

  test "counts pages in the open and in an object stream" do
    for pages <- [1, 2, 10, 101], packed <- [false, true] do
      assert PdfPages.count(Pdf.bytes(pages, packed: packed)) == {:ok, pages}
    end
  end

  test "a page an edit replaced counts once, and one it dropped still counts" do
    again = "3 0 obj\n<< /Type /Page /Parent 2 0 R /Rotate 90 >>\nendobj\n"
    end_of_file = "startxref\n0\n%%EOF\n"
    assert PdfPages.count(Pdf.bytes(2) <> again <> end_of_file) == {:ok, 2}

    fewer = "2 0 obj\n<< /Type /Pages /Kids [3 0 R] /Count 1 >>\nendobj\n"
    assert PdfPages.count(Pdf.bytes(2) <> fewer <> end_of_file) == {:ok, 2}
  end

  test "words in a page's content are no pages" do
    text =
      "9 0 obj\n<< /Length 40 >>\nstream\n7 0 obj << /Type /Page >> endobj\nendstream\nendobj\n"

    pdf = String.replace(Pdf.bytes(1), "trailer", text <> "trailer")
    assert PdfPages.count(pdf) == {:ok, 1}
  end

  test "a file it cannot count is unknown" do
    pdf = Pdf.bytes(3)
    packed = Pdf.bytes(3, packed: true)

    for {why, bytes} <- [
          empty: "",
          renamed: "PK\x03\x04 a spreadsheet",
          only_a_header: "%PDF-1.7\n",
          cut_short: binary_part(pdf, 0, byte_size(pdf) - 30),
          an_object_with_no_end: pdf <> "9 0 obj\n<<",
          encrypted: String.replace(pdf, "/Root 1 0 R", "/Root 1 0 R /Encrypt 9 0 R"),
          no_pages: String.replace(pdf, "/Type /Page ", "/Type /Font "),
          fewer_pages_than_it_says: String.replace(pdf, "/Count 3", "/Count 4"),
          says_none: String.replace(pdf, "/Count 3", "/Count 0"),
          count_kept_elsewhere: String.replace(pdf, "/Count 3", "/Count 9 0 R"),
          no_catalog: String.replace(pdf, "/Type /Catalog", "/Type /Catalogue"),
          other_filter: String.replace(packed, "/FlateDecode", "/LZWDecode"),
          damaged_stream: String.replace(packed, "stream\nx", "stream\ny"),
          index_past_its_stream: String.replace(packed, "/First ", "/First 9"),
          other_object_count: String.replace(packed, "/N 5", "/N 6")
        ] do
      assert {why, PdfPages.count(bytes)} == {why, :unknown}
    end
  end

  # Read again from each word, this file would take minutes.
  @tag timeout: 20_000
  test "a file full of words that start no object is read once" do
    words = :binary.copy(" obj", 256 * 1024)

    assert PdfPages.count(String.replace(Pdf.bytes(1), "trailer", words <> "\ntrailer")) ==
             {:ok, 1}

    ended = words <> "\n9 0 obj\n<< >>\nendobj\n"
    assert PdfPages.count(String.replace(Pdf.bytes(1), "trailer", ended <> "trailer")) == {:ok, 1}
  end

  test "an object stream that expands past the limit is unknown" do
    bomb = :zlib.compress(:binary.copy(<<0>>, 40 * 1024 * 1024))
    assert byte_size(bomb) < 100_000

    stream =
      "9 0 obj\n<< /Type /ObjStm /N 1 /First 4 /Filter /FlateDecode >>\nstream\n" <>
        bomb <> "\nendstream\nendobj\n"

    assert PdfPages.count(String.replace(Pdf.bytes(1), "trailer", stream <> "trailer")) ==
             :unknown
  end
end

defmodule HalC2.Claude.ConversationLoadTest do
  use ExUnit.Case, async: true

  alias HalC2.Claude.ConversationLoad
  alias HalC2.Test.Pdf

  @moduletag :tmp_dir
  @mib 1024 * 1024

  test "a PDF is a document, and counts its pages and its base64", %{tmp_dir: dir} do
    pdf = Pdf.bytes(3)
    {[block], added} = media([file(dir, "spec.pdf", pdf)])

    assert block == %{
             "type" => "document",
             "source" => %{
               "type" => "base64",
               "media_type" => "application/pdf",
               "data" => Base.encode64(pdf)
             }
           }

    assert added["pages"] == 3
    assert added["bytes"] > byte_size(Base.encode64(pdf))
  end

  test "a PDF is known by its type or its name", %{tmp_dir: dir} do
    pdf = Pdf.bytes(1)

    for {name, mime} <- [
          {"scan", "application/pdf"},
          {"scan", "Application/PDF; charset=binary"},
          {"SCAN.PDF", "application/octet-stream"},
          {"scan.pdf", nil}
        ] do
      assert {[%{"type" => "document"}], _} = media([file(dir, name, pdf, mime)])
    end

    assert {[], _} = media([file(dir, "scan.txt", pdf, "text/plain")])
  end

  test "what is no readable PDF is left to its path", %{tmp_dir: dir} do
    gone = %{file(dir, "gone.pdf", "") | path: Path.join(dir, "never-saved.pdf")}
    folder = %{file(dir, "folder.pdf", "") | path: dir}

    for attachment <- [file(dir, "notes.pdf", "just notes"), gone, folder] do
      assert {[], %{"pages" => 0}} = media([attachment])
    end
  end

  test "the page budget is the conversation's", %{tmp_dir: dir} do
    ten = file(dir, "ten.pdf", Pdf.bytes(10))
    assert {[_], _} = media([ten], %{"pages" => 90, "bytes" => 0})
    assert {[], _} = media([ten], %{"pages" => 91, "bytes" => 0})
  end

  test "a PDF there is no room for leaves room for a smaller one after it", %{tmp_dir: dir} do
    sixty = file(dir, "sixty.pdf", Pdf.bytes(60))
    forty = file(dir, "forty.pdf", Pdf.bytes(40))
    assert {[one, two], %{"pages" => 100}} = media([sixty, sixty, forty])
    assert one != two
  end

  test "the byte budget is of the base64, with what the conversation holds", %{tmp_dir: dir} do
    # 19 MiB is 25.3 MiB in base64.
    large = file(dir, "large.pdf", Pdf.bytes(1, size: 19 * @mib))
    assert {[_], _} = media([large])
    assert {[], _} = media([large], %{"pages" => 0, "bytes" => 3 * @mib})

    picture = :crypto.strong_rand_bytes(2 * @mib)
    image = %{file(dir, "shot.png", picture, "image/png") | type: "image"}
    assert {[%{"type" => "image"}], _} = media([large, image])
  end

  test "the text counts as the request writes it" do
    plain = said(String.duplicate("a", 1000))
    # Two bytes each in JSON, and six for a control character.
    assert said(String.duplicate("\"", 1000)) == plain + 1000
    assert said(String.duplicate("\n", 1000)) == plain + 1000
    assert said(String.duplicate(<<1>>, 1000)) == plain + 5000
  end

  test "no PDF is read once the pages are used up", %{tmp_dir: dir} do
    [full, one, two] = files = for n <- [100, 1, 1], do: file(dir, "#{n}.pdf", Pdf.bytes(n))
    assert read_by(fn -> media(files) end) == [full.path]
    assert read_by(fn -> media([one, two], %{"pages" => 100, "bytes" => 0}) end) == []
    assert read_by(fn -> media([one, two], %{"pages" => 98, "bytes" => 0}) end) |> length() == 2
  end

  test "PDFs that do not fit are read up to a limit, and images always", %{tmp_dir: dir} do
    # Each has room for its bytes and not for its pages.
    large = for _ <- 1..5, do: file(dir, "large.pdf", Pdf.bytes(101, size: 19 * @mib))
    small = file(dir, "small.pdf", Pdf.bytes(1))
    image = %{file(dir, "shot.png", "a picture", "image/png") | type: "image"}
    files = large ++ [small, image]

    assert read_by(fn ->
             assert {[%{"type" => "image"}, %{"type" => "document"}], %{"pages" => 1}} =
                      media(files)
           end) == [image.path] ++ Enum.map(Enum.take(large, 2), & &1.path) ++ [small.path]
  end

  test "an image is counted, and never held back", %{tmp_dir: dir} do
    image = %{file(dir, "shot.png", "a picture", "image/png") | type: "image"}
    full = %{"pages" => 100, "bytes" => 100 * @mib}
    assert {[%{"type" => "image"}], %{"pages" => 0, "bytes" => bytes}} = media([image], full)
    assert bytes > 0
  end

  defp said(text), do: elem(ConversationLoad.media(text, [], ConversationLoad.none()), 1)["bytes"]

  # The files `fun` reads, in order.
  defp read_by(fun) do
    session = :trace.session_create(:conversation_load_test, self(), [])
    1 = :trace.function(session, {File, :read, 1}, true, [])

    # The tracer itself is never traced, so `fun` runs in a process of its own.
    task =
      Task.async(fn ->
        receive do
          :go -> fun.()
        after
          5_000 -> exit(:never_traced)
        end
      end)

    1 = :trace.process(session, task.pid, true, [:call])
    send(task.pid, :go)
    Task.await(task)
    delivered = :trace.delivered(session, task.pid)
    assert_receive {:trace_delivered, _, ^delivered}
    :trace.session_destroy(session)
    read_paths()
  end

  defp read_paths do
    receive do
      {:trace, _, :call, {File, :read, [path]}} -> [path | read_paths()]
    after
      0 -> []
    end
  end

  defp media(attachments, load \\ ConversationLoad.none()),
    do: ConversationLoad.media("read this", attachments, load)

  defp file(dir, name, bytes, mime \\ "application/pdf") do
    path = Path.join(dir, "#{System.unique_integer([:positive])}-#{name}")
    File.write!(path, bytes)
    %{type: "file", name: name, mime_type: mime, path: path}
  end
end

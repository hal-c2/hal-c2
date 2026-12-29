defmodule HalC2.AntigravityClientFilesTest do
  # Where Antigravity's `fs/write_text_file` may land: only inside the workspace
  # once every link along the path is followed (upstream #26184).
  use ExUnit.Case, async: true

  alias HalC2.Acp.Antigravity.ClientFiles

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp} do
    ws = Path.join(tmp, "ws")
    outside = Path.join(tmp, "outside")
    File.mkdir_p!(ws)
    File.mkdir_p!(outside)
    %{ws: ws, outside: outside}
  end

  defp write(cwd, path), do: ClientFiles.write(cwd, %{"path" => path, "content" => "x\n"})

  defp outside?({:error, %{"message" => message}}),
    do: message =~ "outside the session workspace."

  defp outside?(_), do: false

  test "missing folders under a link out of the workspace are refused", ctx do
    File.ln_s!(ctx.outside, Path.join(ctx.ws, "out"))

    assert outside?(write(ctx.ws, "out/a/b/file.txt"))
    assert outside?(write(ctx.ws, Path.join(ctx.ws, "out/a/b/file.txt")))
    assert File.ls!(ctx.outside) == []
  end

  test "a link out of the workspace to a place that does not exist yet is refused", ctx do
    File.ln_s!(Path.join(ctx.outside, "x"), Path.join(ctx.ws, "out"))

    assert outside?(write(ctx.ws, "out"))
    assert outside?(write(ctx.ws, "out/a/file.txt"))
    assert File.ls!(ctx.outside) == []
  end

  test "`..` leaves what a link resolved to, as the system reads it", ctx do
    File.mkdir_p!(Path.join(ctx.outside, "deep"))
    File.ln_s!(Path.join(ctx.outside, "deep"), Path.join(ctx.ws, "d"))

    assert outside?(write(ctx.ws, "d/../planted.txt"))
    assert outside?(write(ctx.ws, "../outside/planted.txt"))
    assert outside?(write(ctx.ws, "new/../../outside/planted.txt"))
    assert outside?(write(ctx.ws, "new/../d/planted.txt"))
    assert File.ls!(ctx.outside) == ["deep"]
    assert File.ls!(ctx.ws) == ["d"]
  end

  test "a `..` after a link past a missing folder leaves where the link leads", ctx do
    File.mkdir_p!(Path.join(ctx.outside, "deep"))
    File.ln_s!("..", Path.join(ctx.ws, "b"))
    File.ln_s!(Path.join(ctx.outside, "deep"), Path.join(ctx.ws, "d"))

    assert outside?(write(ctx.ws, "a/../b/.."))
    assert outside?(write(ctx.ws, "a/../b/../x"))
    assert outside?(write(ctx.ws, "a/../d/../planted.txt"))
    assert outside?(ClientFiles.read(ctx.ws, %{"path" => "a/../d/../x"}))
    assert File.ls!(ctx.outside) == ["deep"]
    assert Enum.sort(File.ls!(ctx.ws)) == ["b", "d"]
  end

  # Each link's target passes through a folder that does not exist, so each `..`
  # leads on to the next link; every one of them is followed, to the end.
  test "a chain of links through missing folders cannot read or write outside", ctx do
    File.write!(Path.join(ctx.outside, "x"), "secret\n")
    File.ln_s!("n/../B", Path.join(ctx.ws, "A"))
    File.ln_s!("m/../C", Path.join(ctx.ws, "B"))
    File.ln_s!(ctx.outside, Path.join(ctx.ws, "C"))

    assert outside?(ClientFiles.read(ctx.ws, %{"path" => "A/x"}))
    assert outside?(write(ctx.ws, "A/y"))
    assert File.ls!(ctx.outside) == ["x"]
  end

  # `a` leads through a folder not made yet back to `a`: once the folders a write
  # makes exist it is a loop, so it resolves nowhere and nothing is made.
  test "a link that loops back through a missing folder is refused", ctx do
    File.ln_s!("missing/../a", Path.join(ctx.ws, "a"))

    assert outside?(write(ctx.ws, "a"))
    assert outside?(write(ctx.ws, "a/f"))
    assert File.ls!(ctx.ws) == ["a"]
  end

  test "a link inside the workspace to a folder inside it is written through", ctx do
    File.mkdir_p!(Path.join(ctx.ws, "src"))
    File.ln_s!("src", Path.join(ctx.ws, "alias"))

    assert {:ok, %{}} = write(ctx.ws, "alias/a/file.txt")
    assert File.read!(Path.join(ctx.ws, "src/a/file.txt")) == "x\n"
  end

  test "a workspace reached through a link is the workspace", ctx do
    linked = Path.join(Path.dirname(ctx.ws), "linked")
    File.ln_s!(ctx.ws, linked)

    assert {:ok, %{}} = write(linked, "a/file.txt")
    assert {:ok, %{}} = write(linked, Path.join(linked, "b/file.txt"))
    assert File.read!(Path.join(ctx.ws, "a/file.txt")) == "x\n"
    assert File.read!(Path.join(ctx.ws, "b/file.txt")) == "x\n"
  end

  # Upstream #25292: an image read as text came back as garbled characters.
  test "a file that is not text is refused with what is wrong with it", ctx do
    for {name, bytes, message} <- [
          {"logo.png", <<0x89, "PNG", 0>>, "File 'logo.png' is not a UTF-8 text file."},
          {"data.bin", "abc" <> <<0>>, "File 'data.bin' contains binary data."}
        ] do
      File.write!(Path.join(ctx.ws, name), bytes)
      assert {:error, %{"message" => ^message}} = ClientFiles.read(ctx.ws, %{"path" => name})
    end
  end

  test "an edit finds a workspace file by its place in the workspace", ctx do
    File.mkdir_p!(Path.join(ctx.ws, "src"))
    File.write!(Path.join(ctx.ws, "src/a.ts"), "one\n")
    File.ln_s!("src", Path.join(ctx.ws, "alias"))
    File.write!(Path.join(ctx.outside, "b.ts"), "secret\n")
    File.ln_s!(ctx.outside, Path.join(ctx.ws, "out"))

    for path <- ["src/a.ts", "alias/a.ts", Path.join(ctx.ws, "src/a.ts")],
        do: assert(ClientFiles.before_edit(ctx.ws, path) == {:ok, "src/a.ts", "one\n"})

    assert ClientFiles.before_edit(ctx.ws, "new/c.ts") == {:ok, "new/c.ts", nil}

    for path <- ["src", "out/b.ts", "../outside/b.ts", Path.join(ctx.outside, "b.ts")],
        do: assert(ClientFiles.before_edit(ctx.ws, path) == :error)
  end
end

defmodule HalC2.Steps.Files.FileViewerAndEditing do
  @moduledoc """
  Steps for `features/files/file-viewer-and-editing.feature`: `projects.readFile`
  and `projects.writeFile` over the socket. Absolute paths are the scenario's host
  paths (`HalC2.Test.Mc.Host`).
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions
  import HalC2.Test.Shell, only: [sh: 1]

  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.{Host, World}

  # A PNG's signature and header: bytes that are not text.
  @png <<137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13, 73, 72, 68, 82, 0, 0, 0, 1, 0, 0, 0, 1, 8,
         6, 0, 0, 0, 31, 21, 196, 137>>

  step "{string} holds the text file {string}", %{args: [project, file]} = context do
    write(context, project, file, "export const app = () => \"shop\";\n")
  end

  step "a client reads {string} from {string}", %{args: [file, project]} = context do
    read(context, project, Host.path(context, file), %{})
  end

  step "the file's contents are returned", context do
    assert {:ok, %{"contents" => contents}} = context.reply
    assert contents == context.contents
    context
  end

  # The MC reads through `:file_read`: a kernel read of the file itself never stops short.
  step "{string} in {string} is on a filesystem that returns it a few bytes at a time",
       %{args: [file, project]} = context do
    pieces = :counters.new(1, [])

    World.put_app_env(:file_read, fn file, want ->
      :counters.add(pieces, 1, 1)
      :file.read(file, min(want, 3))
    end)

    context
    |> write(project, file, "export const app = () => \"shöp\";\n")
    |> Map.put(:pieces, pieces)
  end

  step "all of the file's contents are returned", context do
    assert {:ok, %{"contents" => contents, "byteLength" => size}} = context.reply
    assert contents == context.contents
    assert size == byte_size(context.contents)
    assert :counters.get(context.pieces, 1) > div(size, 3)
    context
  end

  # The viewer holds nothing between opens: closing it is not calling the MC again.
  step "the user closed a file and an agent edited it on the host", context do
    context = read(context, "shop", "src/app.ts", %{})
    assert {:ok, %{"contents" => first}} = context.reply
    edited = "export const app = () => \"edited by an agent\";\n"
    refute first == edited
    File.write!(Path.join(World.project(context, "shop").root, "src/app.ts"), edited)
    Map.put(context, :contents, edited)
  end

  step "the user reopens the file", context do
    read(context, "shop", "src/app.ts", %{})
  end

  step "the viewer shows the new text", context do
    assert {:ok, %{"contents" => contents}} = context.reply
    assert contents == context.contents
    context
  end

  step "the result is not marked as truncated", context do
    assert {:ok, %{"truncated" => false}} = context.reply
    context
  end

  step "{string} in {string} is {int} MB", %{args: [file, project, mb]} = context do
    write(context, project, file, String.duplicate("log line\n", div(mb * 1_048_576, 9) + 1))
  end

  step "the first megabyte is returned", context do
    assert {:ok, %{"contents" => contents, "byteLength" => size}} = context.reply
    assert contents == binary_part(context.contents, 0, 1_048_576)
    assert size == byte_size(context.contents)
    context
  end

  step "a client reads {string} from {string} as text", %{args: [file, project]} = context do
    # The examples name a binary file the project holds, or one of its folders.
    path = Path.join(World.project(context, project).root, file)
    unless File.exists?(path), do: write(context, project, file, <<0, 1, 2, 255, 0>> <> @png)
    read(context, project, file, %{"encoding" => "utf8"})
  end

  # A host path names the scenario's host (`HalC2.Test.Mc.Host`), as a client's does.
  step "the MC answers that {string} is not a text file", %{args: [file]} = context do
    refused(context, "binary_file", "'#{shown(context, file)}' is not a text file.")
  end

  step "the MC answers that {string} is not a file", %{args: [file]} = context do
    refused(context, "path_not_file", "'#{shown(context, file)}' is not a file.")
  end

  step "{string} is an image in {string}", %{args: [file, project]} = context do
    write(context, project, file, @png)
  end

  step "a client reads {string} from {string} as base64", %{args: [file, project]} = context do
    read(context, project, file, %{"encoding" => "base64"})
  end

  step "the image bytes are returned", context do
    assert {:ok, %{"contents" => contents, "byteLength" => size}} = context.reply
    assert Base.decode64!(contents) == context.contents
    assert size == byte_size(context.contents)
    context
  end

  step "{string} in {string} is an image of {int} MB", %{args: [file, project, mb]} = context do
    write(context, project, file, @png <> :binary.copy(<<0>>, mb * 1_048_576))
  end

  step "{string} in {string} is an archive", %{args: [file, project]} = context do
    write(context, project, file, <<"PK", 3, 4, 0, 0, 255>>)
  end

  step "only its size is returned, with no bytes, and it is marked truncated", context do
    assert {:ok, %{"contents" => "", "byteLength" => size, "truncated" => true}} = context.reply
    assert size == byte_size(context.contents)
    context
  end

  step "the MC answers that the file is binary and cannot be read as text", context do
    assert {:error, message, %{"failure" => "binary_file"}} = context.reply
    assert message =~ "is binary and cannot be read as text"
    context
  end

  step "{string} holds {string} as a link to the binary file {string}",
       %{args: [project, link, target]} = context do
    root = World.project(context, project).root
    File.write!(Path.join(root, target), @png)
    File.ln_s!(target, Path.join(root, link))
    context
  end

  step "{string} holds a named pipe {string} nobody writes to",
       %{args: [project, pipe]} = context do
    {_, 0} = System.cmd("mkfifo", [Path.join(World.project(context, project).root, pipe)])
    context
  end

  # The call came back at all: a read that opened the pipe would still be waiting.
  step "the MC answers that {string} is not a file without waiting", %{args: [file]} = context do
    refused(context, "path_not_file", "'#{file}' is not a file.")
  end

  step "the folder of {string} was replaced by a file", %{args: [project]} = context do
    root = World.project(context, project).root
    File.rm_rf!(root)
    File.write!(root, "not a folder\n")
    context
  end

  step "the MC answers that the project folder is not a folder", context do
    assert {:error, message, %{"failure" => "workspace_root_not_directory"}} = context.reply
    assert message =~ "is not a folder"
    context
  end

  step "the host has the file {string}", %{args: [file]} = context do
    path = Host.path(context, file)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, "- buy milk\n")
    Map.merge(context, %{contents: "- buy milk\n", host_before: "- buy milk\n"})
  end

  step "a client paired without terminal access", context do
    scopes = HalC2.Auth.standard_scopes() -- ["terminal:operate"]
    World.put_client(context, "no terminal", Mc.connect_as(context.mc, Mc.pair(scopes, "Phone")))
  end

  step "a client paired with terminal access", context do
    scopes = HalC2.Auth.standard_scopes()
    World.put_client(context, "terminal", Mc.connect_as(context.mc, Mc.pair(scopes, "Desktop")))
  end

  step "that client writes {string} in {string}", %{args: [file, project]} = context do
    write_at(
      context,
      World.project(context, project).root,
      Host.path(context, file),
      "no terminal"
    )
  end

  step "that client writes {string} with the project folder {string}",
       %{args: [file, folder]} = context do
    write_at(context, Host.path(context, folder), file, "no terminal")
  end

  step "a client writes {string} with the project folder {string}",
       %{args: [file, folder]} = context do
    write_at(context, Host.path(context, folder), file, "terminal")
  end

  step "that client writes {string} in the worktree", %{args: [file]} = context do
    write_at(context, context.worktree, file, "no terminal")
  end

  step "{string} exists in the worktree with the written contents", %{args: [file]} = context do
    assert {:ok, _} = context.reply
    assert File.read!(Path.join(context.worktree, file)) == context.written
    context
  end

  defp write_at(context, cwd, file, client) do
    Mc.ensure(HalC2.Workspace)
    contents = "export const written = #{System.unique_integer([:positive])};\n"
    input = %{"cwd" => cwd, "relativePath" => file, "contents" => contents}
    {reply, context} = World.call(context, "projects.writeFile", input, client)
    Map.merge(context, %{reply: reply, written: contents})
  end

  step "the MC answers that client that {word} is required", %{args: [scope]} = context do
    message = "#{scope} is required"

    assert {:error, ^message,
            %{"_tag" => "EnvironmentScopeRequiredError", "requiredScope" => ^scope}} =
             context.reply

    context
  end

  step "the file comes back under its full path", context do
    assert {:ok, %{"relativePath" => path}} = context.reply
    assert Path.type(path) == :absolute
    context
  end

  step "{string} has the written contents", %{args: [file]} = context do
    assert {:ok, %{"relativePath" => path}} = context.reply
    assert path == Host.path(context, file)
    assert File.read!(path) == context.written
    context
  end

  step "the outside file {string} has the written contents", %{args: [file]} = context do
    basename = Path.basename(file)
    assert {:ok, %{"relativePath" => ^basename}} = context.reply
    assert File.read!(Host.path(context, file)) == context.written
    context
  end

  step "the host has {word} at {string}", %{args: [_article, file]} = context do
    host(context, file, nil)
  end

  step "the host has a {word} at {string}", %{args: [kind, file]} = context do
    host(context, file, kind)
  end

  step "the host has a {word} file at {string}", %{args: [kind, file]} = context do
    host(context, file, kind)
  end

  step "the host has a text file larger than {int} MB at {string}",
       %{args: [mb, file]} = context do
    host(context, file, {:large, mb})
  end

  step "the MC answers that {string} is outside the project and not there yet",
       %{args: [file]} = context do
    assert {:error, message, %{"failure" => "workspace_path_outside_root"}} = context.reply
    assert message =~ Host.path(context, file)
    context
  end

  step "the MC answers that {string} is larger than {int} MB", %{args: [file, mb]} = context do
    refused(context, "operation_failed", "'#{Host.path(context, file)}' is larger than #{mb} MB.")
  end

  step "{string} in {string} is {int} MB of text with a multibyte character across the one-megabyte mark",
       %{args: [file, project, mb]} = context do
    # One byte short of the read limit, then a two-byte character across it.
    head = String.duplicate("a", 1_048_575)
    rest = String.duplicate("b", mb * 1_048_576)
    write(context, project, file, head <> "é" <> rest)
  end

  step "the returned text ends before that character", context do
    assert {:ok, %{"contents" => contents, "truncated" => true}} = context.reply
    assert contents == String.duplicate("a", 1_048_575)
    context
  end

  step "it does not end in a replacement character", context do
    assert {:ok, %{"contents" => contents}} = context.reply
    refute String.ends_with?(contents, "\uFFFD")
    assert String.valid?(contents)
    context
  end

  step "a project contains a file named {string}", %{args: [file]} = context do
    beside = String.trim(file)
    refute beside == file
    context = write(context, "shop", beside, "another file\n")
    write(context, "shop", file, "the named file\n")
  end

  step "a client reads and saves {string}", %{args: [file]} = context do
    context = read(context, "shop", file, %{})
    read = context.reply
    context = write_at(context, World.project(context, "shop").root, file, "default")
    Map.put(context, :read, read)
  end

  step "the MC reads and writes {string} without trimming its name onto {string}",
       %{args: [file, beside]} = context do
    root = World.project(context, "shop").root
    contents = context.contents
    assert {:ok, %{"relativePath" => ^file, "contents" => ^contents}} = context.read
    assert {:ok, %{"relativePath" => ^file}} = context.reply
    assert File.read!(Path.join(root, file)) == context.written
    assert File.read!(Path.join(root, beside)) == "another file\n"
    context
  end

  step "a workspace file contains bytes that are not valid UTF-8", context do
    write(context, "shop", "menu.txt", <<"caf", 0xE9, " au lait\n">>)
  end

  step "a client requests to read that file for editing", context do
    read(context, "shop", "menu.txt", %{})
  end

  # `not_utf8` tells a client which text it could offer to convert; the answer is a
  # binary file's, and carries no contents to save back.
  step "the MC refuses it as a binary file so invalid bytes are never silently replaced with U+FFFD",
       context do
    context = refused(context, "not_utf8", "'menu.txt' is not a text file.")
    assert {:error, _, detail} = context.reply
    refute Map.has_key?(detail, "contents")
    refute inspect(detail) =~ "\uFFFD"

    assert File.read!(Path.join(World.project(context, "shop").root, "menu.txt")) ==
             context.contents

    context
  end

  step "a workspace text file and a workspace JSON file each begin with a UTF-8 byte-order mark",
       context do
    context
    |> write("shop", "hal-c2.json", "\uFEFF" <> ~s({"spaces": {"files": []}, /* mine */}\n))
    |> write("shop", "notes.txt", "\uFEFFone\n")
  end

  # Once as an editor that keeps the mark sends the text, then as one that dropped it
  # on loading does.
  step "the user edits and saves the text file and the MC parses the JSON file", context do
    root = World.project(context, "shop").root
    context = read(context, "shop", "notes.txt", %{})
    assert {:ok, %{"contents" => "\uFEFF" <> text}} = context.reply

    {saved, context} =
      Enum.map_reduce(["\uFEFF" <> text <> "two\n", text <> "three\n"], context, fn edited,
                                                                                    context ->
        input = %{"cwd" => root, "relativePath" => "notes.txt", "contents" => edited}
        {reply, context} = World.call(context, "projects.writeFile", input)
        assert {:ok, _} = reply
        {File.read!(Path.join(root, "notes.txt")), context}
      end)

    Map.merge(context, %{saved: saved, parsed: HalC2.ProjectFile.load(root)})
  end

  step "the saved text file retains its leading UTF-8 BOM and the JSON file parses cleanly",
       context do
    assert context.saved == ["\uFEFFone\ntwo\n", "\uFEFFone\nthree\n"]
    assert context.parsed == {:ok, %{"spaces" => %{"files" => []}}}
    context
  end

  step "the disk {string} in {string} is on fills up halfway through a save",
       %{args: [file, project]} = context do
    World.put_app_env(:file_write, fn
      # The `.gitignore` the text is hidden by, which comes first.
      file, "*\n" -> :file.write(file, "*\n")
      file, text -> with :ok <- :file.write(file, half(text)), do: {:error, :enospc}
    end)

    write(context, project, file, "export const app = () => \"shop\";\n")
  end

  step "the save is refused because there is no space left on the device", context do
    assert {:error, message, %{"_tag" => "ProjectWriteFileError"}} = context.reply
    assert message =~ "no space left on device"
    context
  end

  # The save's process is what is killed: nothing it would still do is done.
  step "the MC was killed halfway through saving {string} in {string}",
       %{args: [file, project]} = context do
    World.put_app_env(:file_save_notes, true)
    context = write(context, project, file, "export const app = () => \"shop\";\n")
    Mc.ensure(HalC2.Workspace)

    World.put_app_env(:file_write, fn
      file, "*\n" ->
        :file.write(file, "*\n")

      file, text ->
        :ok = :file.write(file, half(text))
        Process.exit(self(), :kill)
        Process.sleep(60_000)
    end)

    root = World.project(context, project).root
    input = %{"cwd" => root, "relativePath" => file, "contents" => "export const app = 1;\n"}
    {_pid, ref} = spawn_monitor(fn -> HalC2.Workspace.write_file(input) end)
    assert_receive {:DOWN, ^ref, _, _, :killed}, 5_000
    assert [_left] = beside(root, file)
    context
  end

  step "{string} in {string} holds its old text, with nothing left beside it",
       %{args: [file, project]} = context do
    # A start clears what a kill left in a task of its own.
    for task <- Task.Supervisor.children(:sys.get_state(HalC2.Workspace).tasks) do
      ref = Process.monitor(task)
      assert_receive {:DOWN, ^ref, _, _, _}, 5_000
    end

    root = World.project(context, project).root
    assert File.read!(Path.join(root, file)) == context.contents
    assert beside(root, file) == []
    context
  end

  step "the save of {string} in {string} is halfway through",
       %{args: [file, project]} = context do
    context = write(context, project, file, "export const app = () => \"shop\";\n")
    Mc.ensure(HalC2.Workspace)
    parent = self()

    World.put_app_env(:file_write, fn
      file, "*\n" ->
        :file.write(file, "*\n")

      file, text ->
        :ok = :file.write(file, half(text))
        send(parent, :halfway)
        Process.sleep(60_000)
    end)

    input = %{
      "cwd" => World.project(context, project).root,
      "relativePath" => file,
      "contents" => "export const app = 1;\n"
    }

    # Linked, so it ends with the scenario.
    spawn_link(fn -> HalC2.Workspace.write_file(input) end)
    assert_receive :halfway, 5_000
    context
  end

  step "an agent adds everything in {string} to git", %{args: [project]} = context do
    root = World.project(context, project).root
    # The save is still running.
    assert [_beside] = beside(root, "src/app.ts")
    World.git!(root, ~w(add -A))
    Map.put(context, :git_root, root)
  end

  step "git has {string} with its old text, and nothing else from beside it",
       %{args: [file]} = context do
    root = context.git_root
    assert World.git!(root, ["ls-files", "--", Path.dirname(file)]) == file
    assert World.git!(root, ["show", ":" <> file]) == String.trim(context.contents)
    context
  end

  defp half(text), do: binary_part(text, 0, div(byte_size(text), 2))

  defp beside(root, file) do
    path = Path.join(root, file)
    File.ls!(Path.dirname(path)) -- [Path.basename(path)]
  end

  step "the host has the folder {string} with {string} in it",
       %{args: [folder, file]} = context do
    path = Host.path(context, folder)
    File.mkdir_p!(path)
    File.write!(Path.join(path, file), "# Notes\n")
    Map.put(context, :host_folder, {folder, file})
  end

  # As a client that may read the host's files and nothing more.
  step "a client lists {string} and then {string} from {string}",
       %{args: [first, second, project]} = context do
    scopes = HalC2.Auth.standard_scopes() -- ["terminal:operate"]
    reader = Mc.connect_as(context.mc, Mc.pair(scopes, "Phone"))
    context = World.put_client(context, "reader", reader)

    {listings, context} =
      Enum.map_reduce([first, second], context, fn folder, context ->
        {reply, context} = list(context, project, Host.path(context, folder))
        {{folder, reply}, context}
      end)

    Map.merge(context, %{listings: listings, listed_from: project})
  end

  step "each listing returns that folder's entries", context do
    {folder, file} = context.host_folder
    assert [{^folder, study}, {parent, above}] = context.listings
    assert parent == Path.dirname(folder)

    assert study ==
             {:ok,
              %{
                "entries" => [
                  %{"path" => Host.path(context, Path.join(folder, file)), "kind" => "file"}
                ],
                "truncated" => false
              }}

    assert above ==
             {:ok,
              %{
                "entries" => [%{"path" => Host.path(context, folder), "kind" => "directory"}],
                "truncated" => false
              }}

    context
  end

  step "a listing that climbs out of the folder it was given with {string} is refused",
       %{args: [up]} = context do
    {folder, _file} = context.host_folder
    folder = Host.path(context, folder)

    for path <- [Path.join(folder, up), Path.join([folder, up, Path.basename(folder)]), up],
        reduce: context do
      context ->
        {reply, context} = list(context, context.listed_from, path)
        assert {:error, message, %{"failure" => "directory_list_failed"}} = reply
        assert message =~ "is outside the workspace"
        context
    end
  end

  defp list(context, project, folder) do
    Mc.ensure(HalC2.Workspace)
    input = %{"cwd" => World.project(context, project).root, "directoryPath" => folder}
    World.call(context, "projects.listEntries", input, "reader")
  end

  step "the thread's MC runs as the user {string} with the home {string}",
       %{args: [user, home]} = context do
    assert Host.home(context) == Host.path(context, home)
    assert Path.basename(home) == user
    context
  end

  step "the agent linked {string}", %{args: ["~/" <> _ = link]} = context do
    path = Host.path(context, link)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, "- buy milk\n")
    Map.merge(context, %{link: link, contents: "- buy milk\n"})
  end

  # The client sends the link as the agent wrote it: only the MC knows its own home.
  step "the user opens the link", context do
    read(context, "shop", context.link, %{})
  end

  # The panel's part is the clients'. The MC's: the file comes back under the full path
  # the panel takes for a host file, and a reader cannot save it by either name.
  step "{string} opens read-only in the file panel", %{args: [file]} = context do
    path = Host.path(context, file)
    contents = context.contents
    assert {:ok, %{"relativePath" => ^path, "contents" => ^contents}} = context.reply

    scopes = HalC2.Auth.standard_scopes() -- ["terminal:operate"]
    reader = Mc.connect_as(context.mc, Mc.pair(scopes, "Phone"))
    context = World.put_client(context, "reader", reader)
    root = World.project(context, "shop").root

    for name <- [context.link, path], reduce: context do
      context ->
        opened = context.reply
        context = write_at(context, root, name, "reader")
        assert {:error, _, %{"requiredScope" => "terminal:operate"}} = context.reply
        assert File.read!(path) == contents
        Map.put(context, :reply, opened)
    end
  end

  step "the home is the thread's MC's, not the client machine's", context do
    "~/" <> rest = context.link
    assert {:ok, %{"relativePath" => path}} = context.reply
    assert path == Path.join(HalC2.Paths.user_home(), rest)
    refute File.exists?(Path.join(World.project(context, "shop").root, "~"))
    context
  end

  step "the MC refuses the save", context do
    assert {:error, _message, %{"_tag" => "ProjectWriteFileError"}} = context.reply
    context
  end

  step ~r/^"(?<link>[^"]+)" in "(?<project>[^"]+)" is a link to (?<target>the user's home folder|a folder that is not there|a file that is not there)$/,
       %{args: [link, project, target]} = context do
    root = World.project(context, project).root

    {target_path, guard} =
      case target do
        "the user's home folder" ->
          home = Host.home(context)
          File.mkdir_p!(home)
          {home, Path.join(home, "notes.txt")}

        "a folder that is not there" ->
          {"gone-dir", Path.join(root, "gone-dir")}

        "a file that is not there" ->
          {"gone.txt", Path.join(root, "gone.txt")}
      end

    File.ln_s!(target_path, Path.join(root, link))
    Map.put(context, :link_guard, guard)
  end

  step "{string} keeps a bare repository at {string}", %{args: [project, folder]} = context do
    path = Path.join(World.project(context, project).root, folder)
    # No user or system git config: a template there could seed the repository.
    {_, 0} =
      System.cmd("git", ["init", "-q", "--bare", path],
        env: %{"GIT_CONFIG_GLOBAL" => "/dev/null", "GIT_CONFIG_NOSYSTEM" => "1"},
        stderr_to_stdout: true
      )

    context
  end

  step "{string} in {string} is a link to its folder {string}",
       %{args: [link, project, folder]} = context do
    root = World.project(context, project).root
    File.mkdir_p!(Path.join(root, folder))
    File.ln_s!(folder, Path.join(root, link))
    context
  end

  step "nothing outside {string} changed", context do
    refute File.exists?(context.link_guard)
    context
  end

  step "nothing at {string} changed", %{args: [file]} = context do
    if Path.type(file) == :relative do
      # A path in the project, the save's own target or the one its links led to:
      # the refused save left it as it was.
      path = Host.resolved(World.project(context).root, file)
      assert {^path, before} = context[:written_before]
      assert File.read(path) == before

      context
    else
      path = Host.path(context, file)

      case context.host_before do
        nil -> refute File.exists?(path)
        :directory -> assert File.dir?(path)
        contents -> assert File.read!(path) == contents
      end

      context
    end
  end

  step "{string} exists with the written contents", %{args: [file]} = context do
    assert {:ok, _} = context.reply
    assert File.read!(Path.join(World.project(context).root, file)) == context.written
    context
  end

  step "a client reads {string} in {string}", %{args: [file, project]} = context do
    # A link out of the project, to a home folder with its own files.
    if String.starts_with?(file, "link-to-home/") do
      home = Host.path(context, "/home/sam")
      File.mkdir_p!(home)
      File.write!(Path.join(home, ".bashrc"), "export SECRET=1\n")
      File.ln_s!(home, Path.join(World.project(context, project).root, "link-to-home"))
    end

    read(context, project, file, %{})
  end

  step "the MC answers that the path is outside the project", context do
    assert {:error, _, %{"failure" => failure}} = context.reply
    assert failure in ["workspace_path_outside_root", "resolved_path_outside_root"]
    context
  end

  step "the folder of {string} was deleted", %{args: [project]} = context do
    File.rm_rf!(World.project(context, project).root)
    context
  end

  step "a client lists the files of {string}", %{args: [project]} = context do
    Mc.ensure(HalC2.Workspace)

    {reply, context} =
      World.call(context, "projects.listEntries", %{"cwd" => World.project(context, project).root})

    Map.put(context, :reply, reply)
  end

  step "the MC answers that the project folder does not exist", context do
    assert {:error, message, %{"failure" => "workspace_root_not_found"}} = context.reply
    assert message =~ "does not exist"
    context
  end

  # Links in the project's `state` folder lead into the MC's own data: its secrets
  # folder, its token and its state database with the database's write-ahead files.
  # Links are what a project can hold that resolves there; a project folder around
  # the MC's directories is `HalC2.WorkspaceTest`'s. `state/notes.txt` is the
  # project's own file, which the answers must still carry.
  step "the MC's secrets directory or state database sits under a path requested for metadata",
       context do
    root = World.project(context, "shop").root
    data = HalC2.Paths.data_dir()
    state = Path.join(root, "state")
    File.mkdir_p!(state)
    File.write!(Path.join(state, "notes.txt"), "the project's own\n")

    targets =
      for name <- ~w(secrets access-token hal-c2.sqlite hal-c2.sqlite-wal hal-c2.sqlite-shm) do
        File.ln_s!(Path.join(data, name), Path.join(state, name))
        "state/" <> name
      end

    assert File.dir?(Path.join(data, "secrets"))
    assert File.regular?(Path.join(data, "hal-c2.sqlite"))
    Map.put(context, :mc_state_links, targets)
  end

  # Every way a client learns what is in a folder: the index, a search by name, and
  # one folder's children.
  step "a client asks for metadata on that path", context do
    Mc.ensure(HalC2.Workspace)
    root = World.project(context, "shop").root

    calls = [
      {"projects.listEntries", %{}},
      {"projects.listEntries", %{"directoryPath" => "state"}},
      {"projects.searchEntries", %{"query" => "", "limit" => 200}}
      | for(
          query <- ~w(state secrets access-token sqlite wal shm),
          do: {"projects.searchEntries", %{"query" => query, "limit" => 200}}
        )
    ]

    {paths, context} =
      Enum.flat_map_reduce(calls, context, fn {method, input}, context ->
        {reply, context} = World.call(context, method, Map.put(input, "cwd", root))
        assert {:ok, %{"entries" => entries}} = reply, "#{method}: #{inspect(reply)}"
        {Enum.map(entries, & &1["path"]), context}
      end)

    Map.put(context, :metadata_paths, Enum.uniq(paths))
  end

  step "the MC returns nothing for it", context do
    assert "state/notes.txt" in context.metadata_paths

    for link <- context.mc_state_links,
        do:
          refute(link in context.metadata_paths, "#{link} in #{inspect(context.metadata_paths)}")

    context
  end

  # The scenario's MC runs on; its directories are now a folder of the project's
  # repository. The user has files of the same names in a folder of their own.
  step "the MC keeps its state in a folder of the repository of {string}",
       %{args: [project]} = context do
    root = World.project(context, project).root
    context = mc_state(context, root)
    World.put_app_env(:home, Path.join(root, "mc-home"))
    context
  end

  # The other MC's start is what makes and marks its directories; it keeps running, as
  # far as this one can tell.
  step "another MC has started with its home in a folder of the repository of {string}",
       %{args: [project]} = context do
    root = World.project(context, project).root
    home = Path.join(root, "mc-home")
    HalC2.Paths.ensure!(Map.new([:config, :data, :state, :cache], &{&1, home}))
    mc_state(context, root)
  end

  step "the MC keeps its state in a folder of the submodule {string} of {string}",
       %{args: [name, project]} = context do
    root = World.project(context, project).root
    submodule = Path.join(root, name)
    File.mkdir_p!(submodule)
    World.git!(submodule, ~w(init -q))
    World.commit!(submodule, %{"lib.txt" => "lib\n"}, "lib")
    World.git!(root, ["-c", "advice.addEmbeddedRepo=false", "add", name])
    World.git!(root, ["commit", "-q", "-m", "lib"])
    :ok = HalC2.Checkpoint.capture(root, "refs/hal-c2/test/before")

    home = Path.join(submodule, "mc-home")
    File.mkdir_p!(home)
    File.write!(Path.join(home, "access-token"), "mc secret\n")
    World.put_app_env(:home, home)
    assert World.git!(root, ~w(status --porcelain)) =~ name
    Map.put(context, :submodule, submodule)
  end

  step "the submodule {string} of {string} also has a file the user edited", context do
    File.write!(Path.join(context.submodule, "lib.txt"), "edited\n")
    context
  end

  step "the submodule {string} of {string} also has a new file of the user's", context do
    File.write!(Path.join(context.submodule, "new.txt"), "new\n")
    context
  end

  step "the submodule {string} of {string} also has another commit checked out", context do
    World.commit!(context.submodule, %{"lib.txt" => "next\n"}, "next")
    context
  end

  step "the folder {string} of {string} is marked as an MC's, and git tracks the marker",
       %{args: [folder, project]} = context do
    root = marked_folder(context, folder, project)
    World.git!(root, ["add", Path.join(folder, HalC2.HomeMarker.name())])
    World.git!(root, ["commit", "-q", "-m", "lib"])
    context
  end

  step "the folder {string} of {string} is marked as an MC's, and git tracks another file beside it",
       %{args: [folder, project]} = context do
    root = marked_folder(context, folder, project)
    World.commit!(root, %{Path.join(folder, "old.ts") => "old\n"}, "lib")
    context
  end

  defp marked_folder(context, folder, project) do
    root = World.project(context, project).root
    File.mkdir_p!(Path.join(root, folder))
    :ok = HalC2.HomeMarker.write(Path.join(root, folder))
    root
  end

  step "the user has a new file {string} in {string}", %{args: [file, project]} = context do
    write(context, project, file, "export const fresh = 1;\n")
  end

  step "a client reviews the changes of {string}", %{args: [project]} = context do
    review(context, World.project(context, project).root)
  end

  step "a client reviews the changes of {string} and commits everything",
       %{args: [project]} = context do
    root = World.project(context, project).root
    cwd = %{"cwd" => root}
    %{status: status, review: review} = context = review(context, root)

    # A client that asks for one by name.
    {contents, context} =
      World.call(
        context,
        "review.getDiffFileContents",
        Map.merge(cwd, %{
          "sourceKind" => "working-tree",
          "changeType" => "new",
          "oldPath" => "mc-home/access-token",
          "newPath" => "mc-home/access-token"
        })
      )

    {events, context} =
      World.git_action(context, root, "commit", %{"commitMessage" => "Everything"})

    assert %{"kind" => "action_finished"} = List.last(events)
    {after_commit, context} = World.call!(context, "vcs.refreshStatus", cwd)

    Map.merge(context, %{
      contents: contents,
      answers: [status, review, contents, events, after_commit],
      result: List.last(events)["result"],
      after_commit: after_commit,
      committed: tree(root, "HEAD") -- ["README.md"]
    })
  end

  step "the MC names, shows and commits none of its state files", context do
    none_named(context)
  end

  # The folder's name is told, which the user gave it; no file in it is.
  step "the MC names, shows and commits none of the other MC's state files", context do
    none_named(context)
  end

  step "the commit says which folder it left out as another MC's", context do
    assert context.result["toast"]["description"] ==
             "Everything\nLeft out as another MC's: mc-home."

    context
  end

  step "a client can neither read the other MC's state files nor find them in a listing of {string}",
       %{args: [project]} = context do
    root = World.project(context, project).root

    for name <- [HalC2.HomeMarker.name() | context.mc_state] do
      assert {:error, _, _} = read(context, project, "mc-home/" <> name, %{}).reply
    end

    {%{"entries" => all}, context} =
      World.call!(context, "projects.listEntries", %{"cwd" => root})

    {%{"entries" => top}, context} =
      World.call!(context, "projects.listEntries", %{"cwd" => root, "directoryPath" => ""})

    paths = Enum.map(all ++ top, & &1["path"])
    assert "docs/access-token" in paths
    refute Enum.any?(paths, &(&1 =~ ~r{^mc-home(/|$)}))
    context
  end

  step "{string} is listed, shown and committed", %{args: [file]} = context do
    assert file in Enum.map(context.status["workingTree"]["files"], & &1["path"])
    dirty = Enum.find(context.review["sources"], &(&1["kind"] == "working-tree"))
    assert file in Enum.map(dirty["files"], & &1["path"])
    assert dirty["diff"] =~ "+++ b/#{file}\n"
    assert file in context.committed
    refute context.result["toast"]["description"] =~ "Left out"
    refute context.after_commit["hasWorkingTreeChanges"]
    context
  end

  step "a client can read {string} in {string}", %{args: [file, project]} = context do
    context = read(context, project, file, %{})
    assert {:ok, %{"contents" => contents}} = context.reply
    assert contents == File.read!(Path.join(World.project(context, project).root, file))
    context
  end

  step "{string} is neither listed, shown nor committed", %{args: [name]} = context do
    # `src/app.ts` is the feature's background.
    assert Enum.map(context.status["workingTree"]["files"], & &1["path"]) == ["src/app.ts"]
    dirty = Enum.find(context.review["sources"], &(&1["kind"] == "working-tree"))
    assert Enum.map(dirty["files"], & &1["path"]) == ["src/app.ts"]
    refute dirty["diff"] =~ name
    # The last commit but one is the submodule's own.
    root = String.replace_suffix(context.submodule, "/" <> name, "")
    assert World.git!(root, ~w(diff --name-only HEAD~ HEAD)) == "src/app.ts"
    refute context.after_commit["hasWorkingTreeChanges"]
    refute inspect(context.answers, limit: :infinity, printable_limit: :infinity) =~ "mc secret"
    context
  end

  # git's diff has no line for a submodule whose only change is a new file.
  step "{string} is listed as changed, and reviewed as git diffs it", %{args: [name]} = context do
    assert name in Enum.map(context.status["workingTree"]["files"], & &1["path"])
    root = String.replace_suffix(context.submodule, "/" <> name, "")
    diffed = World.git!(root, ["diff", "HEAD", "--", name])
    dirty = Enum.find(context.review["sources"], &(&1["kind"] == "working-tree"))
    assert name in Enum.map(dirty["files"], & &1["path"]) == (diffed != "")
    assert dirty["diff"] =~ "+Subproject commit" == (diffed != "")
    context
  end

  step "a checkpoint of {string} has {string} as it was before the MC's state was there",
       %{args: [project, name]} = context do
    root = World.project(context, project).root
    diff = ["diff", "--name-only", "refs/hal-c2/test/before", "refs/hal-c2/test/mc-state", "--"]
    assert World.git!(root, diff ++ [name]) == ""
    :ok = HalC2.Checkpoint.restore(root, "refs/hal-c2/test/before")
    assert File.read!(Path.join(context.submodule, "mc-home/access-token")) == "mc secret\n"
    context
  end

  defp none_named(context) do
    # The path a client asked for itself is all the refusal repeats.
    assert {:error, message, _} = context.contents
    assert message =~ "resolves outside the review workspace"

    for answer <- context.answers -- [context.contents] do
      text = inspect(answer, limit: :infinity, printable_limit: :infinity)
      refute text =~ "mc-home/"
      refute text =~ "mc secret"
    end

    refute inspect(context.contents) =~ "mc secret"
    refute Enum.any?(context.committed, &String.starts_with?(&1, "mc-home"))
    refute context.after_commit["hasWorkingTreeChanges"]
    context
  end

  step "the user's own files of the same names are listed, shown and committed", context do
    users = context.users
    assert Enum.sort(Enum.map(context.status["workingTree"]["files"], & &1["path"])) == users
    assert context.status["workingTree"]["insertions"] == length(users)

    dirty = Enum.find(context.review["sources"], &(&1["kind"] == "working-tree"))
    assert Enum.sort(Enum.map(dirty["files"], & &1["path"])) == users
    for name <- context.mc_state, do: assert(dirty["diff"] =~ "+the user's #{name}")

    assert Enum.sort(context.committed) == users
    context
  end

  step "a checkpoint of {string} holds none of the MC's state files, and restoring it leaves them as they are",
       %{args: [project]} = context do
    none_stored(context, World.project(context, project).root)
  end

  step "a checkpoint of {string} holds none of the other MC's state files, and restoring it leaves them as they are",
       %{args: [project]} = context do
    none_stored(context, World.project(context, project).root)
  end

  defp none_stored(context, root) do
    ref = "refs/hal-c2/test/mc-state"
    assert Enum.sort(tree(root, ref)) == Enum.sort(["README.md" | context.users])

    # The user's file is put back; what the MC wrote since stays.
    File.write!(Path.join(root, "docs/access-token"), "changed\n")
    File.write!(Path.join(root, "mc-home/access-token"), "mc secret, a newer one\n")
    File.write!(Path.join(root, "mc-home/cluster"), "mc secret of later\n")
    :ok = HalC2.Checkpoint.restore(root, ref)

    assert File.read!(Path.join(root, "docs/access-token")) == "the user's access-token\n"
    assert File.read!(Path.join(root, "mc-home/access-token")) == "mc secret, a newer one\n"
    assert File.read!(Path.join(root, "mc-home/cluster")) == "mc secret of later\n"

    for name <- context.mc_state -- ["access-token"],
        do: assert(File.read!(Path.join([root, "mc-home", name])) == "mc secret #{name}\n")

    context
  end

  # As the MC did before it left its own files out: it knows of none in the repository.
  step "an older version saved the files of a turn in {string}",
       %{args: [project]} = context do
    root = World.project(context, project).root
    at = World.iso_from_now(0)
    context = World.create_thread(context, "Old turn", project)
    id = World.thread_id(context, "Old turn")
    run = %{"id" => "run-1", "ordinal" => 1, "rootNodeId" => "node-1"}
    World.add_run(context, "Old turn", "completed", at, run)
    scope = HalC2.Checkpoint.scope(id, "run-1", "node-1", nil, root, at)
    World.put_entity(context, "Old turn", "checkpoint-scope", scope["id"], %{"s" => scope})

    home = Application.fetch_env!(:hal_c2, :home)
    Application.put_env(:hal_c2, :home, Mc.tmp_dir(context.mc, "older"))
    saved = HalC2.Checkpoint.capture_run(root, scope["id"], 1, "run-1", "node-1", id, at)
    Application.put_env(:hal_c2, :home, home)
    assert %{"status" => "ready", "ref" => ref} = saved
    World.put_entity(context, "Old turn", "checkpoint", saved["id"], %{"s" => saved})

    if context[:mc_state], do: assert(reachable(root) =~ "mc secret access-token")
    Map.merge(context, %{old_checkpoint: ref, old_commit: World.git!(root, ["rev-parse", ref])})
  end

  # What the MC's start runs in the background, run to its end; twice, as with a second start.
  step "the updated MC looks through old checkpoints", context do
    Mc.ensure({Registry, keys: :unique, name: HalC2.Vcs.Registry})
    Mc.ensure({DynamicSupervisor, name: HalC2.Vcs.Supervisor, strategy: :one_for_one})

    %{start: {Task, :start_link, [clean]}} =
      Enum.find(HalC2.Application.children(), &match?(%{id: :old_checkpoint_secrets}, &1))

    :ok = clean.()
    :ok = clean.()
    context
  end

  step "git finds none of the MC's state files from the checkpoints of {string}",
       %{args: [project]} = context do
    root = World.project(context, project).root
    assert Enum.sort(tree(root, context.old_checkpoint)) == ["README.md" | context.users]
    found = reachable(root)
    refute found =~ "mc secret"
    refute found =~ "mc-home"
    assert found =~ "the user's access-token"
    context
  end

  step "restoring the turn brings back the user's own files of the same names", context do
    root = World.project(context, "shop").root
    for name <- context.mc_state, do: File.write!(Path.join([root, "docs", name]), "changed\n")
    :ok = HalC2.Checkpoint.restore(root, context.old_checkpoint)

    for name <- context.mc_state,
        {folder, text} <- [{"docs", "the user's"}, {"mc-home", "mc secret"}],
        do: assert(File.read!(Path.join([root, folder, name])) == "#{text} #{name}\n")

    context
  end

  step "the thread says once that old checkpoints of {string} held the access token, and how to replace it",
       %{args: [project]} = context do
    assert [%{"title" => title, "message" => message}] = notices(context)
    assert title == "Access token found in old checkpoints"
    root = HalC2.Paths.canonical(World.project(context, project).root)
    assert message =~ "made in #{project} (#{root}) held HAL-C2's own files, its access token"
    assert message =~ "removed those files from the checkpoints"
    assert message =~ "If this repository was ever copied or shared, replace the token"
    assert message =~ "delete #{HalC2.Web.token_path()} and start HAL-C2 again"
    assert message =~ "Git keeps the old copies for a while"
    assert message =~ "gc --prune=now"
    context
  end

  step "the turn in {string} keeps the checkpoint it had", %{args: [project]} = context do
    root = World.project(context, project).root
    assert World.git!(root, ["rev-parse", context.old_checkpoint]) == context.old_commit
    context
  end

  step "the thread says nothing of old checkpoints", context do
    assert notices(context) == []
    context
  end

  # An MC's state files in `mc-home`, and the user's of the same names in `docs`.
  defp mc_state(context, root) do
    names = ~w(access-token secrets/key hal-c2.sqlite settings.json)

    for name <- names, {folder, text} <- [{"mc-home", "mc secret"}, {"docs", "the user's"}] do
      path = Path.join([root, folder, name])
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, "#{text} #{name}\n")
    end

    # `src/app.ts` is the feature's background.
    users = Enum.sort(["src/app.ts" | Enum.map(names, &("docs/" <> &1))])
    Map.merge(context, %{mc_state: names, users: users})
  end

  defp review(context, root) do
    Mc.ensure({Registry, keys: :unique, name: HalC2.Vcs.Registry})
    Mc.ensure({DynamicSupervisor, name: HalC2.Vcs.Supervisor, strategy: :one_for_one})
    :ok = HalC2.Checkpoint.capture(root, "refs/hal-c2/test/mc-state")
    {status, context} = World.call!(context, "vcs.refreshStatus", %{"cwd" => root})
    {review, context} = World.call!(context, "review.getDiffPreview", %{"cwd" => root})
    Map.merge(context, %{status: status, review: review})
  end

  # --- opening in an editor --------------------------------------------------------------
  # Every editor here is a fake on a PATH the scenario owns, reporting over TCP the display
  # it was given and its arguments.

  step "Project A is already open in a VS Code window", context do
    context = context |> editor_host() |> editor("code")
    project_a = Mc.tmp_dir(context.mc, "project-a")
    context = open_in(context, project_a, "vscode")
    assert {_, ["code", "--new-window", ^project_a]} = started(context)
    context
  end

  step "the user opens Project B's workspace in VS Code", context do
    project_b = Mc.tmp_dir(context.mc, "project-b")
    context |> Map.put(:folder, project_b) |> open_in(project_b, "vscode")
  end

  step "VS Code opens Project B in a new window instead of replacing Project A's window",
       context do
    assert {_, ["code", "--new-window", folder]} = started(context)
    assert folder == context.folder
    context
  end

  step "the user opens the existing project folder {string} in VS Code",
       %{args: [name]} = context do
    context = context |> editor_host() |> editor("code")
    folder = Path.join(Mc.tmp_dir(context.mc, "projects"), name)
    File.mkdir_p!(folder)
    context |> Map.put(:folder, folder) |> open_in(folder, "vscode")
  end

  step "a new window opens the entire folder {string}", %{args: [name]} = context do
    assert Path.basename(context.folder) == name
    assert {_, ["code", "--new-window", folder]} = started(context)
    assert folder == context.folder
    context
  end

  step "the environment's host is Linux with both \"zeditor\" and the OpenZFS \"zed\" on its path",
       context do
    context = context |> editor_host() |> zfs_daemon("usr-bin") |> editor("zeditor")
    context
  end

  step "\"zeditor\" is started for {string}", %{args: [file]} = context do
    assert {_, ["zeditor", target]} = started(context)
    assert target == project_file(context, file)
    context
  end

  step "\"zed\" is used only where \"zeditor\" is not installed", context do
    target = project_file(context, "src/app.ts")
    local = Path.join(Host.home(context), ".local/bin")

    # The editor itself under the name `zed`: still second to `zeditor`.
    context = editor(context, "zed", local)
    context = open_in(context, target, "zed")
    assert {_, ["zeditor", ^target]} = started(context)

    File.rm!(Path.join(context.editor_bin, "zeditor"))
    context = open_in(context, target, "zed")
    assert {_, ["zed", ^target]} = started(context)
    context
  end

  step "the environment's host is Linux with only the OpenZFS \"zed\" on its path", context do
    context |> editor_host() |> zfs_daemon("usr-bin")
  end

  step "the user looks at the editors to open {string} in", %{args: [_file]} = context do
    available_editors(context)
  end

  step ~r/^"Zed" is not offered$/, context do
    refute "zed" in context.editors
    context
  end

  step "the environment's host is macOS without Zed.app installed", context do
    context = editor_host(context)
    World.put_app_env(:os_type, {:unix, :darwin})
    context
  end

  step "only the OpenZFS \"zed\" binary sits in an sbin directory or beside \"zpool\" on PATH",
       context do
    context |> zfs_daemon("sbin") |> zfs_daemon("zfs-bin")
  end

  step "the user opens the \"Open in\" menu for a project", context do
    available_editors(context)
  end

  step "{string} is not offered as an editor", %{args: ["Zed"]} = context do
    refute "zed" in context.editors
    context
  end

  step "the environment's host is Linux and its MC started before the user logged in to the desktop",
       context do
    context = context |> editor_host() |> editor("code")

    # The MC has no display; the login handed systemd the session's variables after it
    # had started.
    World.put_os_env("DISPLAY", nil)

    script(Path.join(context.editor_bin, "hal-c2-test-systemctl"), """
    [ "$*" = "--user show-environment" ] || exit 1
    printf '%s\\n' 'DISPLAY=:7' 'WAYLAND_DISPLAY=wayland-7' \\
      "XAUTHORITY=\\$'/run/user/7/x authority'" 'HAL_C2_TEST_OTHER=leaked'
    """)

    World.put_app_env(:editor_systemctl, "hal-c2-test-systemctl")
    context
  end

  step "the user opens {string} in {string}", %{args: [file, editor]} = context do
    id = Map.fetch!(%{"Zed" => "zed", "VS Code" => "vscode"}, editor)
    open_in(context, project_file(context, file), id)
  end

  step "\"VS Code\" opens {string} on the user's desktop session", %{args: [file]} = context do
    assert {session, ["code", target]} = started(context)
    assert target == project_file(context, file)
    assert session == ":7,wayland-7,/run/user/7/x authority,"
    context
  end

  step "an environment's host has SSH listening and Tailscale stopped with a stale MagicDNS name",
       context do
    {:ok, socket} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(socket)
    World.put_app_env(:remote_open_ssh_port, port)
    # The answers are what counts here, however long a busy machine takes to run the fake.
    World.put_app_env(:remote_open_budget_ms, 60_000)
    World.put_app_env(:tailscale_timeout_ms, 60_000)

    tailscale = Path.join(Mc.tmp_dir(context.mc, "tailscale"), "tailscale")
    World.put_app_env(:tailscale_command, [tailscale])

    context
    |> Map.merge(%{ssh_listener: socket, tailscale: tailscale})
    |> tailscale("Stopped")
  end

  step "the MC resolves remote open targets for the environment", context do
    Mc.ensure(HalC2.Settings)
    Mc.ensure(HalC2.HostDiscovery)
    context |> read_config(51) |> await_targets(51, [local_target()])
  end

  step "the unreachable tailnet hostname is omitted and only reachable targets such as \".local\" remain",
       context do
    assert HalC2.HostDiscovery.settled()["remoteOpenTargets"] == [local_target()]
    context
  end

  step "once Tailscale returns to running the tailnet target is advertised again on the next refresh",
       context do
    # Another client's read is what looks again; the first client is told.
    context
    |> tailscale("Running")
    |> read_config(52)
    |> await_targets(51, [%{"kind" => "tailscale", "host" => "box.tail.ts.net"}, local_target()])
  end

  # `tailscale status --json` names this machine whether or not Tailscale runs.
  defp tailscale(context, state) do
    status = %{"BackendState" => state, "Self" => %{"DNSName" => "box.tail.ts.net."}}

    script(context.tailscale, """
    [ "$*" = "status --json" ] || exit 1
    printf '%s\\n' #{sh(JSON.encode!(status))}
    """)

    context
  end

  defp local_target do
    {:ok, hostname} = :inet.gethostname()
    short = hostname |> List.to_string() |> String.split(".") |> hd()
    %{"kind" => "mdns", "host" => short <> ".local"}
  end

  # Reading the config is what has the MC look for the targets again.
  defp read_config(context, id) do
    client =
      World.client(context)
      |> Mc.sub(id, %{"type" => "config", "environment" => context.mc.environment})

    World.put_client(context, client)
  end

  # Waits for the config of subscription `id` that follows a look with any answer, and
  # checks the targets in it.
  defp await_targets(context, id, targets) do
    HalC2.HostDiscovery.settled()

    {frame, client} =
      Mc.await(World.client(context), fn frame ->
        frame["t"] == "config" and frame["id"] == id and
          frame["config"]["remoteOpenTargets"] not in [[], context[:targets]]
      end)

    assert frame["config"]["remoteOpenTargets"] == targets
    context |> World.put_client(client) |> Map.put(:targets, targets)
  end

  defp project_file(context, file), do: Path.join(World.project(context, "shop").root, file)

  # A Linux host with a display, its own HOME and a PATH of the scenario's fake programs
  # and the tools they and the launch need, so no editor of this machine is found or run.
  defp editor_host(context) do
    Host.home(context)
    editor_bin = Mc.tmp_dir(context.mc, "editor-bin")
    tools = Mc.tmp_dir(context.mc, "tools")

    for tool <- ~w(env bash setsid perl id), path = System.find_executable(tool) do
      File.ln_s!(path, Path.join(tools, tool))
    end

    {:ok, socket} =
      :gen_tcp.listen(0, [:binary, packet: :line, active: false, ip: {127, 0, 0, 1}])

    {:ok, port} = :inet.port(socket)

    World.put_os_env("PATH", editor_bin <> ":" <> tools)
    World.put_os_env("DISPLAY", ":0")
    World.put_os_env("WAYLAND_DISPLAY", nil)
    World.put_os_env("XAUTHORITY", nil)
    World.put_app_env(:os_type, {:unix, :linux})
    World.put_app_env(:editor_system_dirs, [])
    World.put_app_env(:editor_app_dirs, [])

    Map.merge(context, %{editor_bin: editor_bin, launches: socket, launch_port: port})
  end

  defp script(path, body) do
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, "#!/usr/bin/env bash\n" <> body)
    File.chmod!(path, 0o755)
  end

  defp editor(context, name, dir \\ nil) do
    script(Path.join(dir || context.editor_bin, name), """
    exec 3<>/dev/tcp/127.0.0.1/#{context.launch_port}
    printf '%s\\x1f' "$DISPLAY,$WAYLAND_DISPLAY,$XAUTHORITY,$HAL_C2_TEST_OTHER" #{sh(name)} "$@" >&3
    printf '\\n' >&3
    """)

    context
  end

  defp notices(context) do
    for %{"type" => "system_notice"} = item <-
          context
          |> World.thread_id("Old turn")
          |> HalC2.Streams.state()
          |> HalC2.StreamState.list("turn-item"),
        do: item
  end

  # The names and contents of all git finds from the repository's checkpoints.
  defp reachable(root) do
    refs =
      root |> World.git!(~w(for-each-ref --format=%\(refname\) refs/hal-c2)) |> String.split()

    objects = World.git!(root, ["rev-list", "--objects" | refs])

    contents =
      for line <- String.split(objects, "\n", trim: true),
          [id | _name] = String.split(line, " "),
          String.trim(World.git!(root, ["cat-file", "-t", id])) == "blob",
          do: World.git!(root, ["cat-file", "blob", id])

    Enum.join([objects | contents], "\n")
  end

  defp tree(root, ref),
    do:
      root |> World.git!(["ls-tree", "-r", "--name-only", ref]) |> String.split("\n", trim: true)

  # OpenZFS's event daemon, on the PATH after what is there already: in an `sbin` folder,
  # or in any other beside `zpool`.
  defp zfs_daemon(context, folder) do
    dir = Path.join(Mc.tmp_dir(context.mc, "zfs"), folder)
    script(Path.join(dir, "zed"), "exit 1\n")
    if folder != "sbin", do: script(Path.join(dir, "zpool"), "exit 1\n")
    World.put_os_env("PATH", System.get_env("PATH") <> ":" <> dir)
    context
  end

  defp open_in(context, target, editor) do
    input = %{"cwd" => target, "editor" => editor}
    {reply, context} = World.call(context, "shell.openInEditor", input)
    assert {:ok, nil} = reply
    context
  end

  # The next program started: `{display, [name | arguments]}`.
  defp started(context) do
    {:ok, conn} = :gen_tcp.accept(context.launches, 5_000)
    {:ok, line} = :gen_tcp.recv(conn, 0, 5_000)
    :gen_tcp.close(conn)

    [display | argv] =
      line |> String.trim_trailing("\n") |> String.trim_trailing("\x1f") |> String.split("\x1f")

    {display, argv}
  end

  defp available_editors(context) do
    Map.put(context, :editors, HalC2.Editors.available())
  end

  defp write(context, project, file, contents) do
    path = Path.join(World.project(context, project).root, file)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, contents)
    Map.put(context, :contents, contents)
  end

  defp read(context, project, file, input) do
    Mc.ensure(HalC2.Workspace)

    {reply, context} =
      World.call(
        context,
        "projects.readFile",
        Map.merge(input, %{"cwd" => World.project(context, project).root, "relativePath" => file})
      )

    Map.put(context, :reply, reply)
  end

  defp shown(context, file),
    do: if(Path.type(file) == :absolute, do: Host.path(context, file), else: file)

  # What the host holds at `file` before the scenario writes it.
  defp host(context, file, kind) do
    path = Host.path(context, file)
    File.mkdir_p!(Path.dirname(path))

    before =
      case kind do
        nil ->
          nil

        "folder" ->
          File.mkdir_p!(path)
          :directory

        "binary" ->
          File.write!(path, @png)
          @png

        {:large, mb} ->
          contents = String.duplicate("log line\n", div(mb * 1_048_576, 9) + 1)
          File.write!(path, contents)
          contents
      end

    Map.put(context, :host_before, before)
  end

  defp refused(context, failure, message) do
    assert {:error, ^message, %{"failure" => ^failure}} = context.reply
    context
  end
end

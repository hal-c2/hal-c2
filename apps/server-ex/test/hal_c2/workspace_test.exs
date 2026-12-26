defmodule HalC2.WorkspaceTest do
  use ExUnit.Case, async: false

  import HalC2.Test.Env

  alias HalC2.Test.CallTrace
  alias HalC2.Workspace

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    # Not the git settings of the machine this runs on.
    put_system("GIT_CONFIG_GLOBAL", "/dev/null")
    put_system("GIT_CONFIG_NOSYSTEM", "1")
    root = Path.join(dir, "repo")
    outside = Path.join(dir, "outside")
    File.mkdir_p!(Path.join(root, "src/deep"))
    File.mkdir_p!(outside)
    {_, 0} = System.cmd("git", ~w(init -q -b main), cd: root)
    File.write!(Path.join(root, ".gitignore"), "ignored.log\n")
    File.write!(Path.join(root, "ignored.log"), "noise")
    File.write!(Path.join(root, "README.md"), "Hello World\nhello again\n")
    File.write!(Path.join(root, "src/app.ex"), "defmodule App do\n  def hello, do: :world\nend\n")
    File.write!(Path.join(root, "src/deep/notes.txt"), "applesauce\n")
    File.write!(Path.join(root, "logo.png"), <<137, 80, 78, 71, 0, 0, 1>>)
    File.write!(Path.join(outside, "secret.txt"), "secret")
    File.ln_s!(Path.join(outside, "secret.txt"), Path.join(root, "link.txt"))

    # An empty query orders entries by mtime, newest first, at one-second resolution.
    # Setup writes into src/deep after src, so without pinning, a second boundary
    # crossed during setup makes src/deep the newer one.
    now = System.os_time(:second)
    File.touch!(Path.join(root, "src/deep"), now - 60)
    File.touch!(Path.join(root, "src"), now)

    start_supervised!(Workspace)
    %{root: root}
  end

  test "entries rank by name, filter by kind and images, and skip ignored files", %{root: root} do
    search = &Workspace.search_entries(Map.merge(%{"cwd" => root, "limit" => 10}, &1))

    assert {:ok, %{"entries" => [%{"path" => "src/app.ex"} | _]}} = search.(%{"query" => "@app"})
    assert {:ok, %{"entries" => entries}} = search.(%{"query" => "", "kind" => "directory"})
    assert Enum.map(entries, & &1["path"]) == ["src", "src/deep"]

    assert {:ok, %{"entries" => [%{"path" => "logo.png"}]}} =
             search.(%{"query" => "", "imageOnly" => true})

    # Letters in order match too.
    assert {:ok, %{"entries" => [%{"path" => "src/deep/notes.txt"}]}} =
             search.(%{"query" => "sdnt"})

    assert {:ok, %{"entries" => all}} = search.(%{"query" => "ignored"})
    assert all == []
  end

  # A lookup alone signs Windows in to the host, so the refusal comes first.
  test "on Windows a file on a share outside the project is refused without a lookup",
       %{root: root, tmp_dir: dir} do
    start_supervised!({HalC2.Store, path: Path.join(dir, "projects.sqlite")})
    start_supervised!(HalC2.Streams)
    start_supervised!(HalC2.Shell)
    put_app(:os_type, {:win32, :nt})
    CallTrace.lookups()

    # From a process of its own, as the MC reads for a client: the test's is not traced.
    ask = fn fun, input -> Task.await(Task.async(fn -> fun.(input) end)) end

    for path <- [
          "\\\\attacker.test\\share\\cat.jpg",
          "//attacker.test/share/cat.jpg",
          "/\\attacker.test\\share\\cat.jpg",
          "\\/attacker.test/share\\cat.jpg",
          "\\\\?\\UNC\\attacker.test\\share\\cat.jpg",
          "\\??\\UNC\\attacker.test\\share\\cat.jpg"
        ] do
      for encoding <- ["utf8", "base64"] do
        input = %{"cwd" => root, "relativePath" => path, "encoding" => encoding}

        assert {:error, %{"_tag" => "ProjectReadFileError"}} = ask.(&Workspace.read_file/1, input)
      end

      write = %{"cwd" => root, "relativePath" => path, "contents" => "x"}
      assert {:error, %{"_tag" => "ProjectWriteFileError"}} = ask.(&Workspace.write_file/1, write)

      # Nor as the folder a client says it works in, which no project of this MC is.
      inside = %{
        "cwd" => path,
        "relativePath" => "cat.jpg",
        "directoryPath" => "",
        "query" => "c"
      }

      assert {:error, _} = ask.(&Workspace.read_file/1, inside)
      assert {:error, _} = ask.(&Workspace.list_entries/1, inside)
      assert {:error, _} = ask.(&Workspace.search_entries/1, inside)
      assert {:error, _} = ask.(&Workspace.search_contents/1, inside)
      refute ask.(&Workspace.project_root?/1, path)
    end

    # The trace does tell of a file that is read.
    readme = %{"cwd" => root, "relativePath" => "README.md"}
    assert {:ok, _} = ask.(&Workspace.read_file/1, readme)
    assert CallTrace.looked_up?("README.md")
    refute CallTrace.looked_up?("attacker.test")

    # A URL is no whole path: it names a file in the project, which has none.
    url = %{readme | "relativePath" => "file://attacker.test/share/cat.jpg"}
    assert {:error, _} = ask.(&Workspace.read_file/1, url)
    refute CallTrace.looked_up?(~s("file:))
  end

  test "on Windows a project on a share reads its own files there, and no other share's",
       %{tmp_dir: dir} do
    start_supervised!({HalC2.Store, path: Path.join(dir, "projects.sqlite")})
    start_supervised!(HalC2.Streams)
    start_supervised!(HalC2.Shell)
    :ok = HalC2.Shell.subscribe(self())

    # Written as Windows records it: here the MC would refuse the folder, which is missing.
    share = %{"id" => "share", "title" => "Shop", "workspaceRoot" => "//nas.test/share/shop"}
    {:ok, _} = HalC2.Streams.commit("share", :project, [{"project", "share", %{"s" => share}}])
    assert_receive {:hal_c2_shell, {:rows, _, [{"share", _}]}}, HalC2.Test.Wait.ms()
    put_app(:os_type, {:win32, :nt})
    CallTrace.lookups()

    read = fn cwd, path ->
      Task.async(fn -> Workspace.read_file(%{"cwd" => cwd, "relativePath" => path}) end)
      |> Task.await()
    end

    # Looked up, though this machine has no such share.
    assert {:error, _} = read.("//nas.test/share/shop", "cart.ts")
    assert CallTrace.looked_up?("nas.test/share/shop")

    assert {:error, _} = read.("//nas.test/share/private", "cart.ts")
    assert {:error, _} = read.("//nas.test/share/shop/../private", "cart.ts")
    refute CallTrace.looked_up?("private")
  end

  test "a directory's children say which are ignored", %{root: root} do
    assert {:ok, %{"entries" => entries}} =
             Workspace.list_entries(%{"cwd" => root, "directoryPath" => ""})

    by_path = Map.new(entries, &{&1["path"], &1})
    refute Map.has_key?(by_path, ".git")
    assert %{"kind" => "directory"} = by_path["src"]
    assert %{"ignored" => true} = by_path["ignored.log"]
    refute Map.has_key?(by_path["README.md"], "ignored")

    assert {:ok, %{"entries" => [%{"path" => "src/deep/notes.txt"}]}} =
             Workspace.list_entries(%{"cwd" => root, "directoryPath" => "src/deep"})
  end

  # Git answers for no path inside a submodule from the repository around it.
  test "the rules of a submodule say which of its entries are ignored", %{root: root} do
    ignored = fn directory ->
      {:ok, %{"entries" => entries}} =
        Workspace.list_entries(%{"cwd" => root, "directoryPath" => directory})

      for %{"ignored" => true, "path" => path} <- entries, do: path
    end

    submodule(root, "vendor/ui", "dist/\n")
    submodule(Path.join(root, "vendor/ui"), "icons", "png/\n")

    for path <- ~w(vendor/ui/dist/out.js vendor/ui/ignored.log vendor/ui/icons/png/a.png
                   vendor/ui/icons/dist/b.svg) do
      File.mkdir_p!(Path.dirname(Path.join(root, path)))
      File.write!(Path.join(root, path), "x")
    end

    assert ignored.("vendor") == []
    assert ignored.("vendor/ui") == ["vendor/ui/dist"]
    assert ignored.("vendor/ui/dist") == ["vendor/ui/dist/out.js"]
    assert ignored.("vendor/ui/icons") == ["vendor/ui/icons/png"]

    # A plain clone is no submodule: git answers for it from around it, also inside a
    # submodule, by the rules there and the clone's own.
    for {clone, inside} <- [{"tool", "ignored.log"}, {"vendor/ui/tool", "dist"}] do
      File.mkdir_p!(Path.join([root, clone, inside]))
      repository(Path.join(root, clone), "own\n")
      for name <- ~w(own kept), do: File.write!(Path.join([root, clone, name]), "x")
      File.write!(Path.join([root, clone, inside, "file"]), "x")
      assert Enum.sort(ignored.(clone)) == ["#{clone}/#{inside}", "#{clone}/own"]
    end
  end

  test "a checkout's ignored files are listed, without ignored folders, links and tracked files",
       %{root: root, tmp_dir: dir} do
    File.write!(Path.join(root, ".gitignore"), "*.log\n.env*\nnode_modules/\nzz/only*\n")

    for path <- ~w(.env node_modules/x/.env zz/only1 src/.env.local src/new.txt tracked.log) do
      File.mkdir_p!(Path.dirname(Path.join(root, path)))
      File.write!(Path.join(root, path), "12345")
    end

    {_, 0} = System.cmd("git", ~w(add -f tracked.log), cd: root)
    File.ln_s!(Path.join(dir, "outside/secret.txt"), Path.join(root, ".env.link"))
    File.ln_s!(Path.join(dir, "outside"), Path.join(root, ".env.dir"))

    assert Workspace.list_ignored_files(%{"cwd" => root}) ==
             {:ok,
              %{
                "files" =>
                  for(
                    path <- ~w(.env ignored.log src/.env.local zz/only1),
                    do: %{"path" => path, "byteLength" => 5}
                  ),
                "truncated" => false
              }}

    # A root below the repository's own names its files from itself.
    assert {:ok, %{"files" => [%{"path" => ".env.local"}]}} =
             Workspace.list_ignored_files(%{"cwd" => Path.join(root, "src")})

    assert {:ok, %{"files" => [], "truncated" => false}} =
             Workspace.list_ignored_files(%{"cwd" => Path.join(dir, "outside")})
  end

  # The part of "Adding a project to another machine can search ignored files past the
  # first 200" that is the MC's.
  test "a search of the ignored files reaches past the 200 listed", %{root: root} do
    File.write!(Path.join(root, ".gitignore"), "*.log\n.env*\n")
    for n <- 1..200, do: File.write!(Path.join(root, "a#{n}.log"), "")
    File.mkdir_p!(Path.join(root, "zz-config"))
    File.write!(Path.join(root, "zz-config/.env.local"), "KEY=1")

    assert {:ok, %{"files" => listed, "truncated" => true}} =
             Workspace.list_ignored_files(%{"cwd" => root})

    assert length(listed) == 200
    refute Enum.any?(listed, &(&1["path"] =~ "zz-config"))

    for query <- ["zz-config", " ZZ-Config/.env "] do
      assert Workspace.list_ignored_files(%{"cwd" => root, "query" => query}) ==
               {:ok,
                %{
                  "files" => [%{"path" => "zz-config/.env.local", "byteLength" => 5}],
                  "truncated" => false
                }}
    end
  end

  test "files are read and written inside the root only", %{root: root} do
    assert {:ok, %{"contents" => "Hello World\nhello again\n", "truncated" => false}} =
             Workspace.read_file(%{"cwd" => root, "relativePath" => "./README.md"})

    for {path, failure} <- [
          {"logo.png", "binary_file"},
          {"src", "path_not_file"},
          {"../outside/secret.txt", "workspace_path_outside_root"},
          {"link.txt", "resolved_path_outside_root"}
        ] do
      assert {:error, %{"_tag" => "ProjectReadFileError", "failure" => ^failure}} =
               Workspace.read_file(%{"cwd" => root, "relativePath" => path})
    end

    assert {:ok, %{"relativePath" => "docs/new/guide.md"}} =
             Workspace.write_file(%{
               "cwd" => root,
               "relativePath" => "docs/new/guide.md",
               "contents" => "# Guide"
             })

    assert File.read!(Path.join(root, "docs/new/guide.md")) == "# Guide"

    assert {:error, %{"failure" => "workspace_path_outside_root"}} =
             Workspace.write_file(%{
               "cwd" => root,
               "relativePath" => "../escape.txt",
               "contents" => "x"
             })
  end

  test "containment handles the filesystem root without a double slash" do
    assert Workspace.within?("/", "/home/sam/.bashrc")
    assert Workspace.within?("/", "/")
    refute Workspace.within?("/home/sam", "/home/samantha")
  end

  test "a file outside the root is written back by its full path only when it is text already there",
       %{root: root, tmp_dir: dir} do
    outside = Path.join(dir, "outside")

    write =
      &Workspace.write_file(%{"cwd" => root, "relativePath" => &1, "contents" => "edited\n"})

    secret = Path.join(outside, "secret.txt")

    assert {:ok, %{"relativePath" => ^secret}} = write.(secret)
    assert File.read!(secret) == "edited\n"

    # A link outside the root writes the file it names, which stays a link.
    File.ln_s!(secret, Path.join(outside, "alias.txt"))
    File.write!(secret, "before")
    assert {:ok, _} = write.(Path.join(outside, "alias.txt"))
    assert File.read!(secret) == "edited\n"
    assert {:ok, %File.Stat{type: :symlink}} = File.lstat(Path.join(outside, "alias.txt"))

    File.write!(Path.join(outside, "data.bin"), <<0, 1, 2>>)
    File.write!(Path.join(outside, "big.log"), String.duplicate("x", 1_048_577))

    for {path, failure} <- [
          {"new/file.txt", "workspace_path_outside_root"},
          {"data.bin", "binary_file"},
          {"big.log", "operation_failed"},
          {".", "path_not_file"}
        ] do
      full = Path.join(outside, path)
      before = File.regular?(full) && File.read!(full)

      assert {:error, %{"_tag" => "ProjectWriteFileError", "failure" => ^failure}} = write.(full)
      assert (File.regular?(full) && File.read!(full)) == before
    end

    refute File.exists?(Path.join(outside, "new"))
  end

  for ripgrep <- ["rg", nil] do
    @tag ripgrep: ripgrep
    test "contents search with #{ripgrep || "git grep"}",
         %{root: root, ripgrep: ripgrep} do
      Application.put_env(:hal_c2, :ripgrep, ripgrep)
      on_exit(fn -> Application.delete_env(:hal_c2, :ripgrep) end)
      contents_search(root, ripgrep)
    end
  end

  defp contents_search(root, ripgrep) do
    search = fn query, opts ->
      Workspace.search_contents(
        Map.merge(
          %{
            "cwd" => root,
            "query" => query,
            "limit" => 50,
            "caseSensitive" => false,
            "wholeWord" => false,
            "useRegex" => false
          },
          opts
        )
      )
    end

    assert {:ok, %{"matches" => matches}} = search.("hello", %{})
    paths = matches |> Enum.map(&{&1["path"], &1["lineNumber"]}) |> Enum.sort()
    assert paths == [{"README.md", 1}, {"README.md", 2}, {"src/app.ex", 2}]

    readme = Enum.find(matches, &(&1["path"] == "README.md" and &1["lineNumber"] == 1))
    assert readme["matchRanges"] == [%{"start" => 0, "end" => 5}]

    if ripgrep do
      assert {:ok, %{"matches" => [%{"path" => "README.md", "lineNumber" => 1}]}} =
               search.("hello", %{
                 "caseSensitive" => true,
                 "useRegex" => true,
                 "query" => "^Hel+o"
               })

      assert {:ok, %{"matches" => [], "regexFallbackError" => error}} =
               search.("(unclosed", %{"useRegex" => true})

      assert is_binary(error)
    else
      for query <- ["^Hel+o", "(unclosed"] do
        assert {:error, %{"failure" => "search_index_search_failed", "message" => message}} =
                 search.(query, %{"useRegex" => true})

        assert message =~ "Regex search needs ripgrep"
      end
    end

    # One file with many matching lines keeps at most 100 of them.
    File.write!(Path.join(root, "trace.txt"), String.duplicate("needle\n", 150))
    File.write!(Path.join(root, "one.txt"), "needle\n")

    assert {:ok, %{"matches" => matches}} = search.("needle", %{"limit" => 200})
    assert Enum.count(matches, &(&1["path"] == "trace.txt")) == 100
    assert Enum.any?(matches, &(&1["path"] == "one.txt"))
  end

  test "git grep computes literal ranges, applies the limit, and refuses regex without PCRE",
       %{root: root} do
    Application.put_env(:hal_c2, :ripgrep, nil)
    on_exit(fn -> Application.delete_env(:hal_c2, :ripgrep) end)
    File.write!(Path.join(root, "ranges.txt"), "étotal total\ntotal\n")

    assert {:ok, %{"matches" => [match], "truncated" => true}} =
             Workspace.search_contents(%{
               "cwd" => root,
               "query" => "total",
               "useRegex" => false,
               "limit" => 1
             })

    assert match["lineContent"] == "étotal total"

    assert match["matchRanges"] == [
             %{"start" => 1, "end" => 6},
             %{"start" => 7, "end" => 12}
           ]

    attack = String.duplicate("a", 50_000) <> "bZ"
    File.write!(Path.join(root, "attack.txt"), attack <> "\n")

    search =
      Task.async(fn ->
        Workspace.search_contents(%{
          "cwd" => root,
          "query" => "(a+)+$|Z",
          "useRegex" => true,
          "limit" => 50
        })
      end)

    assert {:error, %{"failure" => "search_index_search_failed", "message" => message}} =
             Task.await(search, 5_000)

    assert message =~ "Regex search needs ripgrep"
  end

  test "a long text file cut at the read limit is still text", %{root: root} do
    path = Path.join(root, "long.txt")
    File.write!(path, String.duplicate("é", 600_000))

    assert {:ok, %{"contents" => contents, "truncated" => true}} =
             Workspace.read_file(%{"cwd" => root, "relativePath" => "long.txt"})

    assert String.valid?(contents)
  end

  test "text in another encoding is told apart from binary data", %{root: root} do
    File.write!(Path.join(root, "latin1.txt"), <<"caf", 0xE9>>)
    File.write!(Path.join(root, "nulls.dat"), <<"a", 0, "b">>)

    assert {:error, %{"failure" => "not_utf8"}} =
             Workspace.read_file(%{"cwd" => root, "relativePath" => "latin1.txt"})

    assert {:error, %{"failure" => "binary_file"}} =
             Workspace.read_file(%{"cwd" => root, "relativePath" => "nulls.dat"})
  end

  test "the MC's own directories are never read, listed or written through workspace RPCs",
       %{tmp_dir: dir, root: root} do
    previous = Application.get_env(:hal_c2, :home)
    home = Path.join(dir, "mc-home")
    Application.put_env(:hal_c2, :home, home)
    on_exit(fn -> Application.put_env(:hal_c2, :home, previous) end)

    worktree = Path.join([home, "worktrees", "thread-1"])
    File.mkdir_p!(worktree)
    File.write!(Path.join(home, "access-token"), "master-token\n")
    File.write!(Path.join(worktree, "code.txt"), "worktree file\n")

    # Absolute host read of the MC's token.
    assert {:error, %{"_tag" => "ProjectReadFileError"}} =
             Workspace.read_file(%{
               "cwd" => root,
               "relativePath" => Path.join(home, "access-token")
             })

    # Relative read and listing rooted inside the MC home.
    assert {:error, %{"_tag" => "ProjectReadFileError"}} =
             Workspace.read_file(%{"cwd" => home, "relativePath" => "access-token"})

    assert {:error, %{"_tag" => "ProjectListEntriesError"}} =
             Workspace.list_entries(%{"cwd" => home})

    assert {:error, %{"_tag" => "ProjectSearchContentsError"}} =
             Workspace.search_contents(%{"cwd" => home, "query" => "master-token"})

    # Absolute write-back into the MC home.
    assert {:error, %{"_tag" => "ProjectWriteFileError"}} =
             Workspace.write_file(%{
               "cwd" => root,
               "relativePath" => Path.join(home, "access-token"),
               "contents" => "replaced"
             })

    assert File.read!(Path.join(home, "access-token")) == "master-token\n"

    # Thread worktrees under the data directory stay usable.
    assert {:ok, %{"contents" => "worktree file\n"}} =
             Workspace.read_file(%{"cwd" => worktree, "relativePath" => "code.txt"})
  end

  test "a project containing the MC's directories does not reach into them, one inside keeps its files",
       %{tmp_dir: dir, root: root} do
    previous = Application.get_env(:hal_c2, :home)
    home = Path.join(dir, "mc-home")
    Application.put_env(:hal_c2, :home, home)
    on_exit(fn -> Application.put_env(:hal_c2, :home, previous) end)

    inner = Path.join(home, "inner")
    File.mkdir_p!(inner)
    File.write!(Path.join(home, "settings.json"), ~s({"secret":"mc-settings"}))
    File.write!(Path.join(inner, "notes.txt"), "inner project\n")

    start_supervised!({HalC2.Store, path: Path.join(dir, "projects.sqlite")})
    start_supervised!(HalC2.Streams)
    start_supervised!(HalC2.Shell)
    :ok = HalC2.Shell.subscribe(self())

    for {id, path} <- [{"around", dir}, {"inside", inner}] do
      {:ok, _} =
        HalC2.Projects.mutate(%{
          "type" => "project.create",
          "projectId" => id,
          "workspaceRoot" => path
        })

      assert_receive {:hal_c2_shell, {:rows, _, [{^id, _}]}}, HalC2.Test.Wait.ms()
    end

    # Nor are they listed among the ignored files of the project around it.
    {_, 0} = System.cmd("git", ~w(init -q), cd: dir)
    File.write!(Path.join(dir, ".gitignore"), "*.json\n.env\n")
    File.write!(Path.join(dir, ".env"), "")

    assert {:ok, %{"files" => [%{"path" => ".env"}]}} =
             Workspace.list_ignored_files(%{"cwd" => dir})

    # Not by an absolute path, from any project.
    assert {:error, %{"_tag" => "ProjectReadFileError"}} =
             Workspace.read_file(%{
               "cwd" => root,
               "relativePath" => Path.join(home, "settings.json")
             })

    assert {:error, %{"_tag" => "ProjectWriteFileError"}} =
             Workspace.write_file(%{
               "cwd" => root,
               "relativePath" => Path.join(home, "settings.json"),
               "contents" => "{}"
             })

    # Nor relatively from the project around it.
    assert {:error, %{"_tag" => "ProjectReadFileError"}} =
             Workspace.read_file(%{"cwd" => dir, "relativePath" => "mc-home/settings.json"})

    assert File.read!(Path.join(home, "settings.json")) == ~s({"secret":"mc-settings"})

    # The project registered inside the MC home keeps its own files.
    assert {:ok, %{"contents" => "inner project\n"}} =
             Workspace.read_file(%{"cwd" => inner, "relativePath" => "notes.txt"})
  end

  test "entries that lead into the MC's own state are left out of every listing and search",
       %{tmp_dir: dir, root: root} do
    previous = Application.get_env(:hal_c2, :home)
    home = Path.join(dir, "mc-home")
    Application.put_env(:hal_c2, :home, home)
    on_exit(fn -> Application.put_env(:hal_c2, :home, previous) end)

    File.mkdir_p!(Path.join(home, "secrets"))
    File.write!(Path.join(home, "access-token"), "master-token\n")
    File.write!(Path.join(home, "hal-c2.sqlite"), "")
    File.write!(Path.join(home, "settings.json"), "{}")

    links = ~w(access-token hal-c2.sqlite secrets settings.json)
    File.mkdir_p!(Path.join(root, "state"))
    File.write!(Path.join(root, "state/notes.txt"), "the project's own\n")
    for name <- links, do: File.ln_s!(Path.join(home, name), Path.join(root, "state/" <> name))

    paths = fn {:ok, %{"entries" => entries}} -> Enum.map(entries, & &1["path"]) end

    for listed <- [
          paths.(Workspace.list_entries(%{"cwd" => root})),
          paths.(Workspace.list_entries(%{"cwd" => root, "directoryPath" => "state"})),
          paths.(Workspace.search_entries(%{"cwd" => root, "query" => "state", "limit" => 50}))
        ] do
      assert "state/notes.txt" in listed
      for name <- links, do: refute(("state/" <> name) in listed)
    end

    # A folder listing of a project around the MC home leaves the home out too.
    assert "mc-home" not in paths.(Workspace.list_entries(%{"cwd" => dir, "directoryPath" => ""}))
    assert "repo" in paths.(Workspace.list_entries(%{"cwd" => dir, "directoryPath" => ""}))
  end

  describe "a file is read as what is in it" do
    setup do
      on_exit(fn -> Application.delete_env(:hal_c2, :file_read) end)
    end

    # What the filesystem answers each read with, given the file and the bytes wanted.
    defp filesystem(read), do: Application.put_env(:hal_c2, :file_read, read)
    defp read(root, path), do: Workspace.read_file(%{"cwd" => root, "relativePath" => path})

    test "handed over a few bytes at a time", %{root: root} do
      filesystem(&:file.read(&1, min(&2, 3)))
      whole = File.read!(Path.join(root, "README.md"))
      size = byte_size(whole)

      assert {:ok, %{"contents" => ^whole, "byteLength" => ^size, "truncated" => false}} =
               read(root, "README.md")
    end

    test "up to exactly the limit, and cut one byte past it", %{root: root} do
      for {size, cut?} <- [{1_048_576, false}, {1_048_577, true}] do
        File.write!(Path.join(root, "log.txt"), String.duplicate("x", size))

        assert {:ok, %{"contents" => contents, "byteLength" => ^size, "truncated" => ^cut?}} =
                 read(root, "log.txt")

        assert byte_size(contents) == 1_048_576
      end
    end

    test "when it has no size and no end", %{root: root, tmp_dir: dir} do
      # As a file in /proc does, it reports 0 bytes; as one still being written, it goes on.
      File.write!(Path.join(root, "endless.txt"), "")
      File.write!(Path.join(root, "endless.png"), "")
      filesystem(fn _file, want -> {:ok, String.duplicate("x", min(want, 40_000))} end)

      assert {:ok, %{"contents" => contents, "byteLength" => 1_048_577, "truncated" => true}} =
               read(root, "endless.txt")

      assert contents == String.duplicate("x", 1_048_576)

      assert {:ok, %{"contents" => "", "byteLength" => size, "truncated" => true}} =
               Workspace.read_file(%{
                 "cwd" => root,
                 "relativePath" => "endless.png",
                 "encoding" => "base64"
               })

      assert size == 10 * 1_048_576 + 1

      # Nor is it one the viewer read whole, so a save by its full path is refused.
      outside = Path.join(dir, "outside/endless.txt")
      File.write!(outside, "")

      assert {:error, %{"failure" => "operation_failed", "message" => message}} =
               Workspace.write_file(%{
                 "cwd" => root,
                 "relativePath" => outside,
                 "contents" => "short"
               })

      assert message =~ "is larger than 1 MB"
      assert File.read!(outside) == ""
    end

    test "when it shrank after its size was asked for", %{root: root} do
      filesystem(fn _file, _want -> :eof end)

      assert {:ok, %{"contents" => "", "byteLength" => 0, "truncated" => false}} =
               read(root, "README.md")
    end

    test "and a read that fails part way is no short file", %{root: root} do
      filesystem(fn _file, _want ->
        if Process.put(:read_once, true), do: {:error, :eio}, else: {:ok, "Hello"}
      end)

      assert {:error, %{"failure" => "operation_failed"}} = read(root, "README.md")
    end
  end

  test "a save keeps the byte-order mark the file starts with", %{root: root, tmp_dir: dir} do
    outside = Path.join(dir, "outside/bom.txt")

    for {file, path} <- [{Path.join(root, "bom.txt"), "bom.txt"}, {outside, outside}],
        {contents, saved} <- [
          {"two\n", "\uFEFFtwo\n"},
          {"\uFEFFtwo\n", "\uFEFFtwo\n"},
          {"", "\uFEFF"}
        ] do
      File.write!(file, "\uFEFFone\n")

      assert {:ok, %{"contents" => "\uFEFFone\n", "byteLength" => 7}} =
               Workspace.read_file(%{"cwd" => root, "relativePath" => path})

      assert {:ok, _} =
               Workspace.write_file(%{
                 "cwd" => root,
                 "relativePath" => path,
                 "contents" => contents
               })

      assert File.read!(file) == saved
    end

    # A file without one, or not there yet, gets only what was saved.
    for path <- ["README.md", "new.txt"] do
      assert {:ok, _} =
               Workspace.write_file(%{"cwd" => root, "relativePath" => path, "contents" => "x"})

      assert File.read!(Path.join(root, path)) == "x"
    end
  end

  describe "a save that fails" do
    setup %{tmp_dir: dir} do
      # What the MC keeps meanwhile goes in a home of its own.
      home = Path.join(dir, "mc")
      File.mkdir_p!(home)
      put_app(:home, home)
      put_app(:file_save_notes, true)
      %{home: home}
    end

    defp save(root, path, contents),
      do: Workspace.write_file(%{"cwd" => root, "relativePath" => path, "contents" => contents})

    # Full when the text is written, not yet at the `.gitignore` it is hidden by.
    defp full_disk do
      put_app(:file_write, fn
        file, "*\n" ->
          :file.write(file, "*\n")

        file, text ->
          :ok = :file.write(file, binary_part(text, 0, div(byte_size(text), 2)))
          {:error, :enospc}
      end)
    end

    test "leaves the old text, says why, and shows nothing beside it", %{root: root} do
      File.chmod!(Path.join(root, "src/app.ex"), 0o755)
      old = File.read!(Path.join(root, "src/app.ex"))
      full_disk()

      assert {:error, %{"_tag" => "ProjectWriteFileError", "message" => message}} =
               save(root, "src/app.ex", String.duplicate("new\n", 40))

      assert message =~ "no space left on device"
      assert File.read!(Path.join(root, "src/app.ex")) == old

      assert {:error, _} = save(root, "src/made.ex", "new\n")
      assert Enum.sort(File.ls!(Path.join(root, "src"))) == ["app.ex", "deep"]
      {status, 0} = System.cmd("git", ~w(status --porcelain -uall), cd: root)
      refute status =~ "made.ex" or status =~ ".hal-c2"
    end

    test "is not remembered in a list made meanwhile", %{root: root} do
      list = fn ->
        {:ok, %{"entries" => entries}} =
          Workspace.list_entries(%{"cwd" => root, "directoryPath" => "src"})

        Enum.map(entries, & &1["path"])
      end

      search = fn ->
        {:ok, %{"entries" => entries}} =
          Workspace.search_entries(%{"cwd" => root, "query" => "save", "limit" => 10})

        Enum.map(entries, & &1["path"])
      end

      parent = self()

      put_app(:file_write, fn file, text ->
        Workspace.invalidate(root)
        send(parent, {:meanwhile, search.()})
        if text == "*\n", do: :file.write(file, text), else: {:error, :enospc}
      end)

      # What git passes over is in no list made meanwhile either.
      for path <- ["src/app.ex", "src/made.ex"] do
        assert {:error, _} = save(root, path, "new\n")
        for _write <- 1..2, do: assert_received({:meanwhile, []})
      end

      # A new file on Windows waits where it is seen (`HalC2.FileSave`).
      put_app(:os_type, {:win32, :nt})
      assert {:error, _} = save(root, "src/made.ex", "new\n")
      assert_received {:meanwhile, [_beside]}
      assert search.() == []
      assert Enum.sort(list.()) == ["src/app.ex", "src/deep"]
    end

    test "leaves no file where the size of one is limited", %{root: root, home: home} do
      # The system itself cuts the write short: no file may pass 4 KiB.
      script = """
      Logger.configure(level: :error)
      Application.put_env(:hal_c2, :home, #{inspect(home)})
      {:ok, _} = Application.ensure_all_started(:exile)
      {:ok, _} = HalC2.Workspace.start_link(nil)
      input = %{"cwd" => #{inspect(root)}, "relativePath" => "README.md"}
      {:error, error} =
        HalC2.Workspace.write_file(Map.put(input, "contents", String.duplicate("n", 20_000)))
      IO.puts(error["message"])
      """

      {said, 0} =
        System.cmd(
          "bash",
          [
            "-c",
            "trap '' XFSZ; ulimit -f 4; exec " <>
              "#{HalC2.Test.Shell.sh(System.find_executable("elixir"))} " <>
              "-e #{HalC2.Test.Shell.sh(script)}"
          ],
          env: [{"ERL_LIBS", Path.join(Mix.Project.build_path(), "lib")}],
          stderr_to_stdout: true
        )

      assert File.read!(Path.join(root, "README.md")) == "Hello World\nhello again\n"
      assert said =~ "file too large"
    end
  end

  test "a save keeps a file's link, other names and mode", %{root: root, tmp_dir: dir} do
    File.ln_s!("src/app.ex", Path.join(root, "app"))
    File.ln!(Path.join(root, "README.md"), Path.join(root, "README"))
    File.chmod!(Path.join(root, "src/app.ex"), 0o755)

    for {path, text} <- [{"app", "run\n"}, {"README.md", "read me\n"}] do
      assert {:ok, %{"relativePath" => ^path}} =
               Workspace.write_file(%{"cwd" => root, "relativePath" => path, "contents" => text})
    end

    assert File.read_link!(Path.join(root, "app")) == "src/app.ex"
    assert File.read!(Path.join(root, "src/app.ex")) == "run\n"
    assert Bitwise.band(File.stat!(Path.join(root, "src/app.ex")).mode, 0o777) == 0o755
    assert File.read!(Path.join(root, "README")) == "read me\n"

    # And one saved by its full path.
    outside = Path.join(dir, "outside/secret.txt")
    File.chmod!(outside, 0o600)

    assert {:ok, _} =
             Workspace.write_file(%{"cwd" => root, "relativePath" => outside, "contents" => "x"})

    assert {File.read!(outside), Bitwise.band(File.stat!(outside).mode, 0o777)} == {"x", 0o600}
    assert File.ls!(Path.dirname(outside)) == ["secret.txt"]
  end

  test "a start clears what a save cut off by a kill left", %{root: root, tmp_dir: dir} do
    home = Path.join(dir, "mc")
    File.mkdir_p!(home)
    put_app(:home, home)
    put_app(:file_save_notes, true)
    parent = self()

    put_app(:file_write, fn _file, _text ->
      send(parent, :writing)
      Process.sleep(60_000)
    end)

    input = %{"cwd" => root, "relativePath" => "src/app.ex", "contents" => "new\n"}
    {pid, ref} = spawn_monitor(fn -> Workspace.write_file(input) end)
    assert_receive :writing, 5_000
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, _, _, _}
    assert length(File.ls!(Path.join(root, "src"))) == 3

    stop_supervised!(Workspace)
    start_supervised!(Workspace)

    for task <- Task.Supervisor.children(:sys.get_state(Workspace).tasks) do
      ref = Process.monitor(task)
      assert_receive {:DOWN, ^ref, _, _, _}, 5_000
    end

    assert Enum.sort(File.ls!(Path.join(root, "src"))) == ["app.ex", "deep"]
  end

  test "names with spaces around them, or of only spaces, are their own", %{root: root} do
    names = ["draft.txt", " draft.txt ", " ", "notes/a.txt", "notes /a.txt", "notes / a.txt"]

    for name <- names do
      assert {:ok, %{"relativePath" => ^name}} =
               Workspace.write_file(%{
                 "cwd" => root,
                 "relativePath" => name,
                 "contents" => "in #{name}"
               })
    end

    for name <- names do
      contents = "in #{name}"
      assert File.read!(Path.join(root, name)) == contents

      assert {:ok, %{"relativePath" => ^name, "contents" => ^contents}} =
               Workspace.read_file(%{"cwd" => root, "relativePath" => name})
    end

    assert {:ok, %{"entries" => entries}} =
             Workspace.list_entries(%{"cwd" => root, "directoryPath" => "notes "})

    assert Enum.map(entries, & &1["path"]) == ["notes / a.txt", "notes /a.txt"]

    for call <- [&Workspace.read_file/1, &Workspace.write_file/1] do
      assert {:error, _} = call.(%{"cwd" => root, "relativePath" => "", "contents" => "x"})
    end
  end

  describe "a folder on the host" do
    setup %{tmp_dir: dir, root: root} do
      study = Path.join(dir, "outside/study")
      File.mkdir_p!(Path.join(study, "drafts"))
      File.write!(Path.join(study, "notes.md"), "# Notes\n")

      list = fn folder ->
        case Workspace.list_entries(%{"cwd" => root, "directoryPath" => folder}) do
          {:ok, %{"entries" => entries}} -> Map.new(entries, &{&1["path"], &1["kind"]})
          {:error, %{"_tag" => "ProjectListEntriesError"} = error} -> error["failure"]
        end
      end

      %{study: study, list: list}
    end

    test "is listed under its full path", %{study: study, list: list} do
      entries = %{
        Path.join(study, "drafts") => "directory",
        Path.join(study, "notes.md") => "file"
      }

      assert list.(study) == entries
      assert list.(study <> "/") == entries
      assert list.(Path.join(study, "drafts")) == %{}
      assert list.(Path.dirname(study))[study] == "directory"

      # What is listed can be read by the same path.
      for {path, "file"} <- entries do
        assert {:ok, %{"contents" => "# Notes\n"}} =
                 Workspace.read_file(%{"cwd" => study, "relativePath" => path})
      end
    end

    test "is not climbed out of, nor listed when it is git's, missing or a file",
         %{study: study, list: list} do
      File.mkdir_p!(Path.join(study, ".git/hooks"))

      for path <- ~w(.. ../study drafts/.. .git .git/hooks notes.md) do
        assert list.(study <> "/" <> path) == "directory_list_failed", path
      end

      assert list.(study <> "/gone") == "directory_not_found"

      refute Map.has_key?(list.(study), Path.join(study, ".git"))
    end

    test "shows its links as what they lead to, but no loop", %{study: study, list: list} do
      File.ln_s!("notes.md", Path.join(study, "alias.md"))
      File.ln_s!(Path.join(study, "drafts"), Path.join(study, "later"))
      File.ln_s!("..", Path.join(study, "up"))
      File.ln_s!("nowhere", Path.join(study, "broken"))

      entries = list.(study)
      assert entries[Path.join(study, "alias.md")] == "file"
      assert entries[Path.join(study, "later")] == "directory"
      refute Map.has_key?(entries, Path.join(study, "up"))
      refute Map.has_key?(entries, Path.join(study, "broken"))
    end

    test "says which entries its own repository ignores", %{study: study, root: root} do
      {_, 0} = System.cmd("git", ~w(init -q -b main), cd: study)
      File.write!(Path.join(study, ".gitignore"), "drafts/\n")

      assert {:ok, %{"entries" => entries}} =
               Workspace.list_entries(%{"cwd" => root, "directoryPath" => study})

      assert for(%{"ignored" => true, "path" => path} <- entries, do: path) ==
               [Path.join(study, "drafts")]
    end

    test "that is the MC's own is hidden, by name and through links",
         %{tmp_dir: dir, study: study, list: list} do
      previous = Application.get_env(:hal_c2, :home)
      home = Path.join(dir, "mc-home")
      Application.put_env(:hal_c2, :home, home)
      on_exit(fn -> Application.put_env(:hal_c2, :home, previous) end)
      File.mkdir_p!(Path.join(home, "secrets"))
      File.write!(Path.join(home, "access-token"), "master-token\n")
      File.ln_s!(home, Path.join(study, "mc"))
      File.ln_s!(Path.join(home, "access-token"), Path.join(study, "token"))

      for path <- [home, Path.join(home, "secrets"), Path.join(study, "mc/secrets")] do
        assert list.(path) == "directory_list_failed", path
      end

      refute Map.has_key?(list.(dir), home)

      assert Map.keys(list.(study)) |> Enum.map(&Path.basename/1) |> Enum.sort() ==
               ["drafts", "notes.md"]
    end
  end

  test "~/ is the MC's home for reading, listing and saving alike", %{root: root, tmp_dir: dir} do
    previous = System.get_env("HOME")
    on_exit(fn -> System.put_env("HOME", previous) end)
    home = Path.join(dir, "outside")
    System.put_env("HOME", home)
    todo = Path.join(home, "todo.txt")
    File.write!(todo, "- buy milk\n")

    assert {:ok, %{"relativePath" => ^todo, "contents" => "- buy milk\n"}} =
             Workspace.read_file(%{"cwd" => root, "relativePath" => "~/todo.txt"})

    assert {:ok, %{"entries" => entries}} =
             Workspace.list_entries(%{"cwd" => root, "directoryPath" => "~/"})

    assert todo in Enum.map(entries, & &1["path"])

    save = &Workspace.write_file(%{"cwd" => root, "relativePath" => &1, "contents" => "- eggs\n"})
    assert {:ok, %{"relativePath" => ^todo}} = save.("~/todo.txt")
    assert File.read!(todo) == "- eggs\n"

    # As by its full path, only a file already there; and a folder named ~ is reached by ./~.
    assert {:error, %{"failure" => "workspace_path_outside_root"}} = save.("~/new.txt")
    refute File.exists?(Path.join(root, "~"))
    assert {:ok, %{"relativePath" => "~/new.txt"}} = save.("./~/new.txt")
    assert File.read!(Path.join(root, "~/new.txt")) == "- eggs\n"
  end

  describe "home_path/1" do
    test "reads ~/ as the user's home and ~\\ only on a Windows host" do
      home = HalC2.Paths.user_home()
      assert HalC2.Workspace.home_path("~/a/b.png") == Path.join(home, "a/b.png")
      assert HalC2.Workspace.home_path("~\\a\\b.png") == "~\\a\\b.png"
      assert HalC2.Workspace.home_path("src/~/a") == "src/~/a"

      Application.put_env(:hal_c2, :os_type, {:win32, :nt})
      on_exit(fn -> Application.delete_env(:hal_c2, :os_type) end)
      assert HalC2.Workspace.home_path("~\\a\\b.png") == Path.join(home, "a/b.png")
    end
  end

  # A repository with one commit at `path`, ignoring `rules`.
  defp repository(path, rules) do
    File.mkdir_p!(path)
    File.write!(Path.join(path, ".gitignore"), rules)

    for args <- [
          ~w(init -q -b main),
          ~w(add .gitignore),
          ~w(-c user.name=Test -c user.email=test@example.com commit -q -m init)
        ],
        do: {_, 0} = System.cmd("git", args, cd: path)
  end

  # One at `path` of the repository `root`, whose index has it as a submodule.
  defp submodule(root, path, rules) do
    repository(Path.join(root, path), rules)
    {_, 0} = System.cmd("git", ["add", path], cd: root, stderr_to_stdout: true)
  end
end

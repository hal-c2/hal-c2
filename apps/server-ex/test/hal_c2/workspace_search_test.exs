defmodule HalC2.WorkspaceSearchTest do
  @moduledoc """
  Which files a project's listing, file search and content search find: the same ones,
  whether ripgrep or git grep reads them, and however slow the listing is.
  """
  use ExUnit.Case, async: false

  import HalC2.Test.Env

  alias HalC2.Workspace

  @moduletag :tmp_dir
  @engines ["rg", nil]
  @posix not match?({:win32, _}, :os.type())

  # The user's git settings are the test's own.
  setup %{tmp_dir: dir} do
    home = Path.join(dir, "home")
    root = Path.join(dir, "repo")
    File.mkdir_p!(home)
    put_system("HOME", home)
    put_system("XDG_CONFIG_HOME", Path.join(home, ".config"))
    put_system("GIT_CONFIG_GLOBAL", Path.join(home, ".gitconfig"))
    put_system("GIT_CONFIG_NOSYSTEM", "1")
    git(dir, ["init", "-q", "-b", "main", root])
    start_supervised!(Workspace)
    %{root: root, home: home, dir: dir}
  end

  describe "ignore rules" do
    # Each way git is told to ignore a file from the top of a repository.
    for {rule, name} <- [
          gitignore: "the .gitignore at the top",
          exclude: ".git/info/exclude",
          repository: "the repository's core.excludesFile",
          user: "the user's core.excludesFile",
          default: "the global git ignore file"
        ] do
      test "#{name} holds in a repository, a folder of it and a linked worktree", context do
        %{root: root, home: home, dir: dir} = context
        ignore(unquote(rule), root, home, "a-*.txt\n/app/top.txt\n")
        write(root, "README.md", "needle\n")
        commit(root)
        worktree = Path.join(dir, "linked")
        git(root, ["worktree", "add", "-q", "-b", "linked", worktree])

        for top <- [root, worktree] do
          write(top, "app/seen.txt", "needle\n")
          for n <- 1..5, do: write(top, "app/a-#{n}.txt", "needle\n")
          # Anchored to the top of the repository, wherever the project starts.
          write(top, "app/top.txt", "needle\n")
          write(top, "app/app/top.txt", "needle\n")

          assert_finds(top, ["README.md", "app/app/top.txt", "app/seen.txt"])
          assert_finds(Path.join(top, "app"), ["app/top.txt", "seen.txt"])

          # What is ignored takes no place on a page.
          assert {["app/app/top.txt"], false} = named(top, "app/app", 1)
          for engine <- @engines, do: assert({[_, _, _], false} = holding(top, engine, 3))
        end
      end
    end

    # ripgrep 13 and 14 each go wrong on the rules above the folder they search, in ways of
    # their own. CI's is 14.
    test "a .gitignore between the top and the project counts from its own folder", context do
      %{root: root, home: home} = context
      # Most of the characters have a meaning in a pattern.
      above = "pkg/.a [1]{é}"
      project = "#{above}/web"
      ignore(:exclude, root, home, "*.tmp\n*.bak\n")
      ignore(:gitignore, root, home, "!kept.tmp\n*.log\n*.out\n")

      write(root, "#{above}/.gitignore", """
      # *.txt

      !kept.log
      !back.out
      a-*.txt
      !a-kept.txt
      /web/top.txt
      web/deep/slash.txt
      web/web/
      **/star.txt
      \\!odd.txt
      !kept.bak
      kept.bak
      """)

      write(root, "#{project}/.gitignore", "!deeper.out\n/own.txt\n")

      ignored =
        ~w(b.tmp b.bak kept.bak b.log b.out a-1.txt star.txt !odd.txt) ++
          ~w(deep/a-1.txt deep/star.txt deep/slash.txt web/seen.txt top.txt own.txt)

      found =
        ~w(seen.txt kept.tmp kept.log back.out deeper.out a-kept.txt slash.txt) ++
          ~w(deep/seen.txt deep/kept.log deep/deeper.out deep/a-kept.txt deep/top.txt) ++
          ~w(deep/own.txt deep/web/deep/slash.txt)

      for file <- ignored ++ found, do: write(root, "#{project}/#{file}", "needle\n")
      # Another project's rules are not this one's.
      write(root, "other/.gitignore", "seen.txt\n")

      assert_finds(Path.join(root, project), found)
    end

    # `*` is what a home folder kept in git has.
    for {rule, pattern} <- [gitignore: "/pkg/", gitignore: "*", exclude: "web/", user: "web"] do
      test "a project #{pattern} in the #{rule} rules covers is read as a plain folder",
           context do
        %{root: root, home: home} = context
        project = Path.join(root, "pkg/web")
        write(project, "tracked.txt", "needle\n")
        commit(root)
        ignore(unquote(rule), root, home, unquote(pattern) <> "\n")
        write(project, ".gitignore", "notes.txt\n")
        write(project, "deep/notes.txt", "needle\n")
        write(project, "node_modules/dep/index.txt", "needle\n")

        assert_finds(project, ["deep/notes.txt", "tracked.txt"])

        # Its folders are listed one at a time too, with nothing in them greyed out.
        assert [".gitignore", "deep", "node_modules", "tracked.txt"] = unmarked(project, "")
        assert ["deep/notes.txt"] = unmarked(project, "deep")

        # `files/1` is given a folder as it is, through a link too.
        link = Path.join(context.dir, "link")
        File.ln_s!(project, link)
        files = [".gitignore", "deep/notes.txt", "tracked.txt"]
        for folder <- [project, link], do: assert(Enum.sort(Workspace.files(folder)) == files)

        # The repository's own project still leaves it out.
        assert_finds(root, [])
      end
    end

    test "a repository in an ignored folder goes by its own rules", context do
      %{root: root, home: home, dir: dir} = context
      ignore(:gitignore, root, home, "/trees/\n")
      commit(root)
      git(root, ["worktree", "add", "-q", "-b", "linked", "trees/linked"])
      git(dir, ["init", "-q", "-b", "main", Path.join(root, "trees/nested")])

      for name <- ["linked", "nested"] do
        top = Path.join(root, "trees/#{name}")
        write(top, ".gitignore", "*.log\n")
        for file <- ["seen.txt", "a.log"], do: write(top, "app/#{file}", "needle\n")
        assert_finds(top, ["app/seen.txt"])
        assert_finds(Path.join(top, "app"), ["seen.txt"])
        assert ["app/seen.txt"] = unmarked(top, "app")
      end
    end

    @tag skip: not @posix
    test "git is asked once whether it ignores a project, and not for one at the top", context do
      %{root: root, home: home, dir: dir} = context
      ignore(:gitignore, root, home, "/ignored/\n")
      for folder <- ["app", "ignored"], do: write(root, "#{folder}/a.txt", "needle\n")
      log = Path.join(dir, "asked")
      put_app(:git_command, script(dir, "git", asked_if_ignored("echo >> '#{log}'")))

      asked = fn project, look ->
        File.write!(log, "")
        Workspace.invalidate(project)
        look.(project)
        log |> File.read!() |> byte_size()
      end

      # A folder is listed without asking when nothing in it is ignored.
      for {project, folder, others} <- [{root, 0, 0}, {"app", 0, 1}, {"ignored", 1, 1}] do
        project = Path.join(root, Path.relative_to(project, root))
        assert {project, asked.(project, &unmarked(&1, ""))} == {project, folder}

        for look <- [&entries/1, &holding(&1, "rg"), &holding(&1, nil)],
            do: assert({project, asked.(project, look)} == {project, others})
      end
    end

    # The project is then in a repository like any other, and git's rules hold in it.
    @tag skip: not @posix
    test "a git that cannot say whether a project is ignored has not said it is", context do
      %{root: root, dir: dir} = context
      write(root, ".gitignore", "*.log\n")
      for file <- ["seen.txt", "a.log"], do: write(root, "app/#{file}", "needle\n")
      put_app(:git_command, script(dir, "git", asked_if_ignored("exit 128")))
      assert_finds(Path.join(root, "app"), ["seen.txt"])

      put_app(:git_command, script(dir, "git", asked_if_ignored("sleep 60")))
      put_app(:content_search_ms, 200)
      Workspace.invalidate(Path.join(root, "app"))
      assert [{"seen.txt", "file"}] = entries(Path.join(root, "app"))
    end

    test "the repository's own rules win over the user's", %{root: root, home: home} do
      ignore(:user, root, home, "*.log\n")
      ignore(:exclude, root, home, "!kept.log\n")
      write(root, "kept.log", "needle\n")
      write(root, "other.log", "needle\n")
      assert_finds(root, ["kept.log"])
    end

    test "a plain folder has none, and is read without its dependencies", context do
      %{dir: dir, home: home} = context
      ignore(:default, nil, home, "*.txt\n")
      plain = Path.join(dir, "plain")
      write(plain, "notes.txt", "needle\n")
      write(plain, "src/node_modules.txt", "needle\n")
      write(plain, "src/node_modules/dep/index.txt", "needle\n")
      assert_finds(plain, ["notes.txt", "src/node_modules.txt"])
    end

    # Found by `prop/hal_c2/workspace_search_prop_test.exs`: ripgrep takes the folder for a
    # part of a repository, and git does not.
    test "a plain folder's .gitignore counts for nothing, below a .git git refuses too",
         context do
      broken = Path.join(context.dir, "broken")
      File.mkdir_p!(Path.join(broken, ".git"))
      write(broken, "plain/.gitignore", "notes.txt\n")
      write(broken, "plain/notes.txt", "needle\n")
      assert_finds(Path.join(broken, "plain"), ["notes.txt"])
    end
  end

  test "a file git tracks is listed after it is deleted, until git is told", %{root: root} do
    write(root, "kept.txt", "needle\n")
    write(root, "old.txt", "needle\n")
    git(root, ~w(add -A))
    File.rm!(Path.join(root, "old.txt"))
    Workspace.invalidate(root)
    assert {["old.txt", "kept.txt"], false} = named(root, ".txt")
    for engine <- @engines, do: assert({["kept.txt"], false} = holding(root, engine))
    git(root, ~w(add -A))
    Workspace.invalidate(root)
    assert {["kept.txt"], false} = named(root, ".txt")
  end

  describe "names" do
    test "two letters the wrong way round still find a file, after every better match", context do
      %{root: root} = context
      in_order = "compo-e-s-r.txt"
      for name <- ["Composer.tsx", in_order, "other.txt"], do: write(root, name, "needle\n")
      assert {[^in_order, "Composer.tsx"], false} = named(root, "compoesr")
      assert {["Composer.tsx"], false} = named(root, "composer")
      # Too short to tell a slip from another word, and nothing to swap.
      assert {[], false} = named(root, "otehx")
      assert {[], false} = named(root, "ohter-")
      assert {["other.txt"], false} = named(root, "ohter")
      assert {[], false} = named(root, "tohe")
      assert {[], false} = named(root, "zzzzzz")
    end

    @tag skip: not @posix
    test "a backslash is part of a name, and the file opens and saves by it", %{root: root} do
      names = ["dir\\sub/plain.txt", "a\\b.txt", "\\lead.txt", "tail\\"]
      for name <- names, do: write(root, name, "needle\n")
      write(root, "a/b.txt", "needle\n")
      assert_finds(root, ["a/b.txt" | names])
      assert {["a\\b.txt"], false} = named(root, "a\\b")

      for name <- names do
        input = %{"cwd" => root, "relativePath" => name}

        assert {:ok, %{"relativePath" => ^name, "contents" => "needle\n"}} =
                 Workspace.read_file(input)

        assert {:ok, %{"relativePath" => ^name}} =
                 Workspace.write_file(Map.put(input, "contents", "saved"))

        assert File.read!(root <> "/" <> name) == "saved"
      end

      assert File.read!(Path.join(root, "a/b.txt")) == "needle\n"
      write(root, "shot\\1.png", <<137, 80, 78, 71>>)

      assert {:ok, %{"contents" => "iVBORw=="}} =
               Workspace.read_file(%{
                 "cwd" => root,
                 "relativePath" => "shot\\1.png",
                 "encoding" => "base64"
               })

      assert {:ok, %{"entries" => [%{"path" => "dir\\sub/plain.txt", "kind" => "file"}]}} =
               Workspace.list_entries(%{"cwd" => root, "directoryPath" => "dir\\sub"})
    end

    test "a backslash separates folders on a Windows host", %{root: root} do
      write(root, "src/app.txt", "needle\n")
      put_app(:os_type, {:win32, :nt})

      assert {:ok, %{"relativePath" => "src/app.txt"}} =
               Workspace.read_file(%{"cwd" => root, "relativePath" => ".\\src\\app.txt"})
    end

    # Upstream #23398: such a folder failed to list.
    @tag skip: not @posix
    test "a folder whose name looks like a way out is listed, except on Windows", context do
      %{root: root, dir: dir} = context
      write(dir, "archive/secret.txt", "secret\n")
      write(root, "..\\archive/q3-notes.md", "notes\n")
      write(root, "exports/2026/q4.md", "notes\n")
      list = &Workspace.list_entries(%{"cwd" => root, "directoryPath" => &1})

      assert {:ok, %{"entries" => [%{"path" => "..\\archive/q3-notes.md", "kind" => "file"}]}} =
               list.("..\\archive")

      assert {:error, %{"failure" => "directory_list_failed"}} = list.("../archive")
      assert {:error, %{"failure" => "directory_not_found"}} = list.("exports\\2026")

      put_app(:os_type, {:win32, :nt})
      assert {:ok, %{"entries" => [%{"path" => "exports/2026/q4.md"}]}} = list.("exports\\2026")
      assert {:error, %{"failure" => "directory_list_failed"}} = list.("..\\archive")
    end

    test "a way out spelled with backslashes is refused on every host", %{root: root, dir: dir} do
      write(dir, "secret.txt", "secret\n")

      for os <- [{:unix, :linux}, {:win32, :nt}],
          path <- ["..\\secret.txt", "src\\..\\..\\secret.txt", "src/..\\..\\secret.txt"] do
        put_app(:os_type, os)
        input = %{"cwd" => root, "relativePath" => path, "contents" => "x"}

        for answer <- [Workspace.read_file(input), Workspace.write_file(input)],
            do: assert({:error, %{"failure" => "workspace_path_outside_root"}} = answer)
      end

      assert File.read!(Path.join(dir, "secret.txt")) == "secret\n"
    end

    @tag skip: not match?({:unix, :linux}, :os.type())
    test "one that is not UTF-8 is left out, and the others are still found", context do
      %{root: root, dir: dir} = context

      for top <- [root, Path.join(dir, "plain")] do
        write(top, "seen.txt", "needle\n")
        File.write!(top <> "/" <> <<"caf", 0xE9, ".txt">>, "needle\n")
        File.mkdir_p!(top <> "/" <> <<"d", 0xFF>>)
        File.write!(top <> "/" <> <<"d", 0xFF, "/in.txt">>, "needle\n")
        assert_finds(top, ["seen.txt"])
      end
    end

    @tag skip: not @posix
    test "a newline or a colon in one does not break the search", %{root: root} do
      names = ["new\nline.txt", "a:1:b.txt", "two\n\nlines/x.txt"]
      for name <- names, do: write(root, name, "needle needle\n")
      assert_finds(root, names)
    end
  end

  describe "links" do
    @describetag skip: not @posix

    test "are listed once, as what they lead to, and never entered", %{root: root, dir: dir} do
      write(root, "real/inner.txt", "needle\n")
      write(root, "target.txt", "needle\n")
      write(dir, "outside/secret.txt", "needle\n")
      write(root, ".gitignore", "link-ignored\n")

      for {link, target} <- [
            {"link-file", "target.txt"},
            {"link-folder", "real"},
            {"link-ignored", "target.txt"},
            {"link-out", "../outside"},
            {"link-out-file", "../outside/secret.txt"},
            {"link-nowhere", "gone"},
            {"link-loop", "link-loop"},
            {"link-top", "."},
            {"link-git", ".git"},
            {"real/link-up", ".."}
          ],
          do: File.ln_s!(target, Path.join(root, link))

      for folder <- [root, plain_copy(root, dir)] do
        # A plain folder has no ignore rules.
        ignored = if folder == root, do: [], else: [{"link-ignored", "file"}]

        assert folder
               |> entries()
               |> Enum.filter(fn {path, _} -> path =~ "link" end)
               |> Enum.sort() ==
                 Enum.sort([{"link-file", "file"}, {"link-folder", "directory"} | ignored])

        # A link's text is its target's, which is found there.
        for engine <- @engines,
            do: assert({["real/inner.txt", "target.txt"], false} = holding(folder, engine))
      end

      assert {:ok, %{"entries" => [%{"path" => "link-folder", "kind" => "directory"}]}} =
               Workspace.search_entries(%{
                 "cwd" => root,
                 "query" => "link",
                 "kind" => "directory"
               })
    end

    test "to the MC's own files are never listed, whatever they lead to", context do
      %{root: root, dir: dir} = context
      mc = Path.join(root, "mc")
      put_app(:home, mc)
      write(mc, "secrets/token.txt", "needle\n")
      write(mc, "settings.json", "needle\n")
      write(root, "seen.txt", "needle\n")
      File.ln_s!("mc/secrets", Path.join(root, "to-folder"))
      File.ln_s!("mc/settings.json", Path.join(root, "to-file"))
      File.ln_s!("mc", Path.join(root, "to-home"))

      # The project holds the MC's home, so nothing is outside it.
      for folder <- [root, plain_copy(root, dir)] do
        put_app(:home, Path.join(folder, "mc"))
        assert_finds(folder, ["seen.txt"])
        assert entries(folder) == [{"seen.txt", "file"}]
      end
    end
  end

  describe "an exact path in an ignored nested worktree" do
    @describetag skip: not @posix

    setup %{root: root} do
      write(root, "src/app.txt", "needle\n")
      write(root, "src/shot.png", <<137, 80, 78, 71>>)
      write(root, ".gitignore", "trees/\n")
      commit(root)
      git(root, ["worktree", "add", "-q", "-b", "nested", "trees/one\ntwo"])
      write(root, "trees/one\ntwo/src/new.txt", "needle\n")
      write(root, "trees/loose/src/loose.txt", "needle\n")
      :ok
    end

    test "is found from the project and from the worktree, and opens", %{root: root} do
      full = "trees/one\ntwo/src/new.txt"

      for query <- [full, "@" <> full, "./" <> full],
          do: assert({[^full], false} = named(root, query))

      assert {[^full], false} = named(root, "src/new.txt")

      assert {:ok, %{"contents" => "needle\n", "relativePath" => ^full}} =
               Workspace.read_file(%{"cwd" => root, "relativePath" => full})

      assert {:ok, %{"entries" => [%{"path" => "trees/one\ntwo/src/shot.png"}]}} =
               Workspace.search_entries(%{
                 "cwd" => root,
                 "query" => "trees/one\ntwo/src/shot.png",
                 "imageOnly" => true
               })
    end

    test "is not found for anything else that is ignored", %{root: root, dir: dir} do
      write(dir, "outside.txt", "needle\n")
      File.ln_s!("../../../outside.txt", Path.join(root, "trees/one\ntwo/way-out.txt"))
      File.ln_s!("../../.git", Path.join(root, "trees/one\ntwo/to-git"))

      for query <- [
            "trees/loose/src/loose.txt",
            "trees/one\ntwo/.git",
            "trees/one\ntwo/way-out.txt",
            "trees/one\ntwo/to-git/HEAD",
            "trees/one\ntwo/../../../outside.txt",
            "trees/one\ntwo/src",
            "trees/one\ntwo/missing.txt",
            Path.join(dir, "outside.txt")
          ],
          do: assert({[], false} = named(root, query), inspect(query))

      # The project's own file of that name is the answer when it has one.
      assert {["src/app.txt"], false} = named(root, "src/app.txt")
    end
  end

  describe "a content search out of time" do
    @describetag skip: not @posix

    test "answers with what it found, in order, cut short, and leaves nothing running",
         %{root: root, dir: dir} do
      write(root, "x.txt", "needle\n")
      pid = Path.join(dir, "pid")

      found =
        for name <- ["z.txt", "a.txt"], do: begin_line(name) <> match_line(name)

      stand_in(dir, """
      printf '%s' '#{found}{"type":"match","data":{"path'
      sleep 300 &
      echo $! > '#{pid}.part'
      mv '#{pid}.part' '#{pid}'
      wait
      """)

      put_app(:content_search_ms, 2_000)
      assert {["a.txt", "z.txt"], true} = holding(root, Path.join(dir, "stand-in"))
      refute alive?(pid |> File.read!() |> String.trim())
    end

    test "says it was cut short when it had found nothing", %{root: root, dir: dir} do
      stand_in(dir, "exec sleep 300")
      put_app(:content_search_ms, 200)
      assert {[], true} = holding(root, Path.join(dir, "stand-in"))

      put_app(:git_command, script(dir, "git", gated("*' grep '*", "exec sleep 300")))
      assert {[], true} = holding(root, nil)
    end

    test "is not a pattern that does not compile, nor a program that fails", context do
      %{root: root, dir: dir} = context
      write(root, "x.txt", "needle (\n")
      input = %{"cwd" => root, "query" => "(", "useRegex" => true}

      assert {:ok, %{"matches" => [_], "truncated" => false, "regexFallbackError" => why}} =
               Workspace.search_contents(input)

      assert why =~ "unclosed group"

      stand_in(dir, "echo 'no such thing' >&2; exit 2")
      put_app(:ripgrep, Path.join(dir, "stand-in"))

      assert {:error, %{"failure" => "search_index_search_failed", "message" => "no such thing"}} =
               Workspace.search_contents(%{input | "useRegex" => false})
    end

    # A file nobody may read ends ripgrep with an error after the whole search.
    test "is not a file that cannot be read", %{root: root} do
      write(root, "locked.txt", "needle\n")
      write(root, "seen.txt", "needle\n")
      File.chmod!(Path.join(root, "locked.txt"), 0)
      assert {["seen.txt"], false} = holding(root, "rg")
    end
  end

  describe "listing a project" do
    @describetag skip: not @posix

    setup %{root: root, dir: dir} do
      write(root, "one.txt", "needle\n")
      gate = Path.join(dir, "gate")
      started = Path.join(dir, "started")
      for fifo <- [gate, started], do: {_, 0} = System.cmd("mkfifo", [fifo])

      # Lists once the test opens the gate, having said that it is there.
      git =
        script(
          dir,
          "git",
          gated("*--others*", """
          if [ -e '#{dir}/fail' ]; then echo 'fatal: index file corrupt' >&2; exit 128; fi
          if [ -e '#{dir}/hold' ]; then echo $$ > '#{started}'; read _ < '#{gate}'; fi
          """)
        )

      put_app(:git_command, git)
      %{git: git}
    end

    test "is done once for all who ask at the same time", %{root: root, dir: dir} do
      File.touch!(Path.join(dir, "hold"))
      asked = for _ <- 1..5, do: Task.async(fn -> named(root, "one") end)
      started(dir)
      await_callers(root, 5)
      open(dir)
      for {names, _} <- Task.await_many(asked), do: assert(names == ["one.txt"])
      # A second listing would be held at the gate.
      assert {["one.txt"], false} = named(root, "one")
    end

    test "holds up neither another project nor a file being read", %{root: root, dir: dir} do
      other = Path.join(dir, "other")
      write(other, "two.txt", "needle\n")
      File.touch!(Path.join(dir, "hold"))
      asked = Task.async(fn -> named(root, "one") end)
      started(dir)
      File.rm!(Path.join(dir, "hold"))

      assert {["two.txt"], false} = named(other, "two")
      assert {["one.txt"], false} = holding(root, "rg")

      assert {:ok, %{"contents" => "needle\n"}} =
               Workspace.read_file(%{"cwd" => root, "relativePath" => "one.txt"})

      open(dir)
      assert {["one.txt"], false} = Task.await(asked)
    end

    test "goes by the last list while a slow one is on its way", %{root: root, dir: dir} do
      assert {["one.txt"], false} = named(root, "one")
      write(root, "one-more.txt", "needle\n")
      Workspace.invalidate(root)
      File.touch!(Path.join(dir, "hold"))
      put_app(:workspace_rescan_wait_ms, 50)
      asked = Task.async(fn -> named(root, "one") end)
      started(dir)
      assert {["one.txt"], false} = Task.await(asked)

      put_app(:workspace_rescan_wait_ms, 30_000)
      asked = Task.async(fn -> named(root, "one") end)
      await_callers(root, 2)
      open(dir)
      assert {["one.txt", "one-more.txt"], false} = Task.await(asked)
    end

    test "is done again for one who asks after a change", %{root: root, dir: dir} do
      File.touch!(Path.join(dir, "hold"))
      first = Task.async(fn -> named(root, "one") end)
      started(dir)
      write(root, "one-more.txt", "needle\n")
      Workspace.invalidate(root)
      second = Task.async(fn -> named(root, "one") end)
      await_callers(root, 2)
      open(dir)
      Task.await(first)
      # The second is held at the gate in its turn.
      started(dir)
      open(dir)
      assert {["one.txt", "one-more.txt"], false} = Task.await(second)
    end

    test "keeps the last list when it fails, and walks the folder without one", context do
      %{root: root, dir: dir} = context
      assert {["one.txt"], false} = named(root, "one")
      File.touch!(Path.join(dir, "fail"))
      write(root, "one-more.txt", "needle\n")
      Workspace.invalidate(root)
      assert {["one.txt"], false} = named(root, "one")

      # With no list to go by, the walk is better than nothing.
      other = Path.join(dir, "other")
      write(other, "two.txt", "needle\n")
      assert {["two.txt"], false} = named(other, "two")
    end

    test "is ended when it hangs, with what the git it runs has started", %{root: root, dir: dir} do
      hangs = "sleep 60 & echo $! > '#{dir}/started'; wait"
      put_app(:git_command, script(dir, "hanging-git", gated("*--others*", hangs)))
      put_app(:workspace_scan_ms, 1_000)
      asked = Task.async(fn -> Workspace.list_entries(%{"cwd" => root}) end)
      child = started(dir)

      assert {:error, %{"failure" => "search_index_create_failed", "message" => message}} =
               Task.await(asked)

      assert message == "Listing the project's files took longer than 1 s."
      assert :ok = gone(child)
      put_app(:git_command, "git")
      put_app(:workspace_scan_ms, 60_000)
      await_callers(root, 0)
      assert {["one.txt"], false} = named(root, "one")
    end
  end

  # --- what is found ----------------------------------------------------------------

  # Every file is one of `paths` by every way there is to find it. Each holds "needle".
  defp assert_finds(root, paths) do
    paths = Enum.sort(paths)
    Workspace.invalidate(root)
    listed = for {path, "file"} <- entries(root), do: path
    assert Enum.sort(listed) -- [".gitignore"] == paths
    {searched, false} = named(root, "")
    assert Enum.sort(searched) -- [".gitignore"] == paths

    for engine <- @engines,
        do: assert({engine, holding(root, engine)} == {engine, {paths, false}})
  end

  defp entries(root) do
    assert {:ok, %{"entries" => entries}} = Workspace.list_entries(%{"cwd" => root})
    for entry <- entries, do: {entry["path"], entry["kind"]}
  end

  # The entries of one folder that are not marked as ignored.
  defp unmarked(root, folder) do
    assert {:ok, %{"entries" => entries}} =
             Workspace.list_entries(%{"cwd" => root, "directoryPath" => folder})

    for entry <- entries, not is_map_key(entry, "ignored"), do: entry["path"]
  end

  defp named(root, query, limit \\ 50) do
    assert {:ok, %{"entries" => entries, "truncated" => truncated}} =
             Workspace.search_entries(%{
               "cwd" => root,
               "query" => query,
               "kind" => "file",
               "limit" => limit
             })

    {Enum.map(entries, & &1["path"]), truncated}
  end

  defp holding(root, engine, limit \\ 50) do
    put_app(:ripgrep, engine)

    assert {:ok, %{"matches" => matches, "truncated" => truncated}} =
             Workspace.search_contents(%{"cwd" => root, "query" => "needle", "limit" => limit})

    {Enum.map(matches, & &1["path"]), truncated}
  end

  # --- the project ------------------------------------------------------------------

  defp write(root, name, contents) do
    path = root <> "/" <> name
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, contents)
  end

  defp ignore(:gitignore, root, _home, rules), do: write(root, ".gitignore", rules)
  defp ignore(:exclude, root, _home, rules), do: write(root, ".git/info/exclude", rules)
  defp ignore(:default, _root, home, rules), do: write(home, ".config/git/ignore", rules)

  defp ignore(:repository, root, home, rules) do
    write(home, "repository-rules", rules)
    git(root, ["config", "core.excludesFile", Path.join(home, "repository-rules")])
  end

  defp ignore(:user, _root, home, rules) do
    write(home, "user-rules", rules)
    write(home, ".gitconfig", "[core]\n\texcludesFile = ~/user-rules\n")
  end

  defp commit(root) do
    git(root, ~w(add -A))
    git(root, ~w(-c user.name=t -c user.email=t@example.com commit -qm one))
  end

  defp git(cwd, args),
    do: assert({_, 0} = System.cmd("git", args, cd: cwd, stderr_to_stdout: true))

  # The same files in no repository.
  defp plain_copy(root, dir) do
    plain = Path.join(dir, "plain")
    {_, 0} = System.cmd("cp", ["-a", root, plain])
    File.rm_rf!(Path.join(plain, ".git"))
    plain
  end

  # --- programs that stand in -------------------------------------------------------

  defp stand_in(dir, body), do: script(dir, "stand-in", body)

  defp script(dir, name, body) do
    path = Path.join(dir, name)
    File.write!(path, "#!/bin/sh\n" <> body <> "\n")
    File.chmod!(path, 0o755)
    path
  end

  # Git, with `body` before the command that matches `pattern`.
  defp gated(pattern, body),
    do:
      "case \"$*\" in #{pattern}) #{body} ;; esac\nexec '#{System.find_executable("git")}' \"$@\""

  # Git, with `body` when it is asked whether the project is itself ignored.
  defp asked_if_ignored(body), do: gated("*check-ignore\\ --no-index*", body)

  # The git that has come to the gate, once one has; `open/1` lets it through.
  defp started(dir) do
    {pid, 0} = System.cmd("cat", [Path.join(dir, "started")])
    String.trim(pid)
  end

  defp open(dir), do: {_, 0} = System.cmd("sh", ["-c", "echo > \"$0\"", Path.join(dir, "gate")])

  defp alive?(pid),
    do: match?({_, 0}, System.cmd("kill", ["-0", pid], stderr_to_stdout: true))

  # `tail --pid` ends when the process has.
  defp gone(pid) do
    {_, 0} = System.cmd("timeout", ["10", "tail", "--pid=#{pid}", "-f", "/dev/null"])
    :ok
  end

  # Until the listing of `root` has `count` callers waiting for it (or for the one after).
  defp await_callers(root, count, tries \\ 500) do
    scan = :sys.get_state(Workspace).scans[Workspace.real(root)]
    waiting = if scan, do: length(scan.waiting) + length(scan.next), else: 0

    if waiting != count do
      assert tries > 0, "#{waiting} callers wait, not #{count}"
      Process.sleep(10)
      await_callers(root, count, tries - 1)
    end
  end

  defp begin_line(name), do: ~s({"type":"begin","data":{"path":{"text":"./#{name}"}}}\n)

  defp match_line(name),
    do:
      ~s({"type":"match","data":{"path":{"text":"./#{name}"},"lines":{"text":"needle\\n"},) <>
        ~s("line_number":1,"submatches":[{"start":0,"end":6}]}}\n)
end

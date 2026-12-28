defmodule HalC2.Steps.Files.Search do
  @moduledoc """
  Steps for `features/files/search.feature`: `projects.searchEntries` and
  `projects.searchContents` over the socket. The paths a search returns go in
  `context.listing` for the shared "is returned" steps.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.Test.{CallTrace, HeldCommand, Mc, WsClient}
  alias HalC2.Test.Mc.{Host, World}

  step "{string} holds {string}, {string}, {string} and {string}",
       %{args: [project, a, b, c, d]} = context do
    root = World.project(context, project).root
    for file <- [a, b, c, d], do: write(root, file, contents(file))
    context
  end

  step ~r/^a client searches "(?<project>[^"]+)" for (?<kind>files|folders|image files) named "(?<query>[^"]*)"$/,
       %{args: [project, kind, query]} = context do
    search_entries(context, project, query, kind, 50)
  end

  step "a client searches {string} for files named {string} with a limit of {int}",
       %{args: [project, query, limit]} = context do
    search_entries(context, project, query, "files", limit)
  end

  step "a client searches {string} for files with an empty query", %{args: [project]} = context do
    search_entries(context, project, "", "files", 50)
  end

  step "{string} is ranked first", %{args: [path]} = context do
    assert [^path | _] = context.listing
    context
  end

  step "{string} is ranked before {string}", %{args: [first, second]} = context do
    ranks = Enum.with_index(context.listing) |> Map.new()
    assert ranks[first] && ranks[second], "#{inspect(context.listing)}"
    assert ranks[first] < ranks[second]
    context
  end

  step "{string} is listed first", %{args: [path]} = context do
    assert [^path | _] = context.listing
    context
  end

  # Fuzzy matching also finds entries below the one named ("src/lib" for "src"), so
  # "only" means the named entry leads and nothing of another kind is returned.
  step "only {string} is returned", %{args: [path]} = context do
    assert [^path | _] = context.listing
    {:ok, %{"entries" => entries}} = context.reply

    for entry <- entries do
      case context.search_kind do
        "folders" -> assert entry["kind"] == "directory"
        "image files" -> assert Path.extname(entry["path"]) in ~w(.png .jpg .jpeg .gif .svg .webp)
      end
    end

    context
  end

  step "{string} holds {int} files named like {string}",
       %{args: [project, count, name]} = context do
    root = World.project(context, project).root
    for n <- 1..count, do: write(root, "generated/#{name}-#{n}.ts", "export {};\n")
    context
  end

  step "{int} entries are returned", %{args: [count]} = context do
    assert length(context.listing) == count
    context
  end

  step "{string} changed most recently", %{args: [file]} = context do
    root = World.project(context).root
    hour_ago = System.os_time(:second) - 3600

    for path <- Path.wildcard(Path.join(root, "**/*"), match_dot: false),
        File.regular?(path),
        do: File.touch!(path, hour_ago)

    File.touch!(Path.join(root, file))
    context
  end

  step "{string} contains the line {string}", %{args: [file, line]} = context do
    write(World.project(context).root, file, "// Checkout page.\n#{line}\n")
    Map.put(context, :line, line)
  end

  step "a client searches the contents of {string} for {string}",
       %{args: [project, query]} = context do
    search_contents(context, project, query, %{})
  end

  step "a client searches the contents of {string} for {string} with matching case",
       %{args: [project, query]} = context do
    search_contents(context, project, query, %{"caseSensitive" => true})
  end

  step "a client searches the contents of {string} for {string} with matching whole words",
       %{args: [project, query]} = context do
    search_contents(context, project, query, %{"wholeWord" => true})
  end

  step "a client searches the contents of {string} for {string} with a regular expression",
       %{args: [project, query]} = context do
    search_contents(context, project, query, %{"useRegex" => true})
  end

  step "a client searches the contents of {string} for {string} as a regular expression",
       %{args: [project, query]} = context do
    search_contents(context, project, query, %{"useRegex" => true})
  end

  step "the line {string} in {string} is returned", %{args: [line, file]} = context do
    assert Enum.any?(context.matches, &(&1["path"] == file and &1["lineContent"] == line)),
           inspect(context.matches)

    context
  end

  step "each match carries its line number and the character range of the match", context do
    assert [_ | _] = context.matches

    for match <- context.matches do
      assert match["lineNumber"] == 2
      assert [_ | _] = match["matchRanges"]

      for %{"start" => start, "end" => stop} <- match["matchRanges"],
          do:
            assert(
              String.downcase(String.slice(match["lineContent"], start, stop - start)) == "total"
            )
    end

    context
  end

  step "matches for the text {string} are returned", %{args: [text]} = context do
    assert [_ | _] = context.matches
    for match <- context.matches, do: assert(match["lineContent"] =~ text)
    context
  end

  step "the result explains why the regular expression was not used", context do
    assert {:ok, %{"regexFallbackError" => reason}} = context.reply
    assert is_binary(reason) and reason != ""
    context
  end

  step "the MC answers that regular expression search needs ripgrep", context do
    assert {:error, message, %{"_tag" => "ProjectSearchContentsError"}} = context.reply
    assert message =~ "Regex search needs ripgrep"
    context
  end

  step "ripgrep is not installed on the environment", context do
    Application.put_env(:hal_c2, :ripgrep, "rg-not-installed")
    ExUnit.Callbacks.on_exit(fn -> Application.delete_env(:hal_c2, :ripgrep) end)
    context
  end

  step "{string} in {string} is {int} MB and contains {string}",
       %{args: [file, project, mb, text]} = context do
    root = World.project(context, project).root
    write(root, file, "#{text}\n" <> String.duplicate("log line\n", div(mb * 1_048_576, 9)))
    context
  end

  step "{string} holds {string} and the folder {string}",
       %{args: [project, file, folder]} = context do
    root = World.project(context, project).root
    # The file this step adds is the newest in the project (an empty search
    # ranks by when files last changed, at second precision).
    hour_ago = System.os_time(:second) - 3600

    for path <- Path.wildcard(Path.join(root, "**/*")),
        File.regular?(path),
        do: File.touch!(path, hour_ago)

    write(root, file, contents(file))
    File.mkdir_p!(Path.join(root, folder))
    context
  end

  step "a client searches {string} for image files and folders with an empty query",
       %{args: [project]} = context do
    Mc.ensure(HalC2.Workspace)

    {reply, context} =
      World.call(context, "projects.searchEntries", %{
        "cwd" => World.project(context, project).root,
        "query" => "",
        "limit" => 50,
        "kind" => "directory",
        "imageOnly" => true
      })

    assert {:ok, %{"entries" => entries}} = reply

    Map.merge(context, %{
      reply: reply,
      search_kind: "image files",
      listing: Enum.map(entries, & &1["path"])
    })
  end

  step "{string} holds {int} files named like {string} and only {int} of them are images",
       %{args: [project, count, name, images]} = context do
    root = World.project(context, project).root
    # The images sit deeper than the other files, so they rank last: a limit taken
    # before the image filter would keep none of them.
    made = for n <- 1..images, do: "generated/assets/icons/#{name}-#{n}.png"
    for file <- made, do: write(root, file, contents("x.png"))

    for n <- 1..(count - images),
        do: write(root, "generated/#{name}-#{n}.ts", "export {};\n")

    Map.put(context, :generated_images, made)
  end

  step "a client searches {string} for image files named {string} with a limit of {int}",
       %{args: [project, query, limit]} = context do
    search_entries(context, project, query, "image files", limit)
  end

  step "the {int} images are returned", %{args: [count]} = context do
    # Those images, and nothing but images: had the limit been applied before
    # the kind filter, the far more numerous other files would crowd them out.
    assert length(context.generated_images) == count

    for file <- context.generated_images,
        do: assert(file in context.listing, "#{file} not in #{inspect(context.listing)}")

    for path <- context.listing,
        do: assert(Path.extname(path) in ~w(.png .jpg .jpeg .gif .svg .webp))

    context
  end

  step "{string} in {string} is one line with {string} after its first {int} characters",
       %{args: [file, project, word, count]} = context do
    root = World.project(context, project).root
    write(root, file, String.duplicate("x", count) <> " " <> word <> "\n")
    context
  end

  step "a client searches the contents of {string} for {string} as plain text",
       %{args: [project, query]} = context do
    search_contents(context, project, query, %{})
  end

  step "a client searches the contents of {string} for {string} matching whole words",
       %{args: [project, query]} = context do
    search_contents(context, project, query, %{"wholeWord" => true})
  end

  step "a client searches the contents of {string} for {string} as a regular expression matching case",
       %{args: [project, query]} = context do
    search_contents(context, project, query, %{"useRegex" => true, "caseSensitive" => true})
  end

  step "a client searches the contents of {string} for {string} with a limit of {int}",
       %{args: [project, query, limit]} = context do
    search_contents(context, project, query, %{"limit" => limit})
  end

  step "the line is returned", context do
    assert Enum.any?(context.matches, &(&1["lineContent"] == context.line)),
           inspect(context.matches)

    context
  end

  step "the line is not returned", context do
    assert {:ok, %{"matches" => _}} = context.reply

    refute Enum.any?(context.matches, &(&1["lineContent"] == context.line)),
           inspect(context.matches)

    context
  end

  step "the match range starts at character {int} of the line", %{args: [start]} = context do
    assert [%{"matchRanges" => [%{"start" => ^start} | _]} | _] = context.matches
    context
  end

  step ~r/^"(?<file>[^"]+)" in "(?<project>[^"]+)" contains "(?<text>[^"]+)" on (?<count>[\d,]+) lines$/,
       %{args: [file, project, text, count]} = context do
    count = count |> String.replace(",", "") |> String.to_integer()
    root = World.project(context, project).root
    write(root, file, String.duplicate("the #{text} so far\n", count))
    # The file is part of the project's content, whatever the machine's own
    # global ignore file says about its kind.
    File.write!(Path.join(root, ".gitignore"), "!#{file}\n", [:append])
    context
  end

  step "{string} contains {string} once", %{args: [file, text]} = context do
    contents = File.read!(Path.join(World.project(context).root, file))
    lines = String.split(contents, "\n")
    assert Enum.count(lines, &(String.downcase(&1) =~ String.downcase(text))) == 1
    context
  end

  step "no more than {int} matches come from {string}", %{args: [count, file]} = context do
    from = Enum.count(context.matches, &(&1["path"] == file))
    assert from <= count, "#{from} matches from #{file}"
    assert from > 0
    context
  end

  # A folder laid out like a home folder stands in for it: what the MC does with a
  # project's folder does not depend on it being `$HOME`, and the scenario must not
  # point the MC at the machine's real one. It is no git repository, as a home
  # folder is not, so the index is the MC's own walk.
  step "the project's folder is the user's home folder", context do
    home = Mc.tmp_dir(context.mc, "home")

    for {file, text} <- [
          {"notes.txt", "groceries\n"},
          {"Documents/report.txt", "quarterly report\n"},
          {".config/app/settings.json", "{}\n"},
          {"OneDrive/plan.docx", "kept only online\n"}
        ],
        do: write(home, file, text)

    context
    |> World.create_project("home", %{"workspaceRoot" => home})
    |> Map.put(:home, home)
  end

  # Every file the VM opens or reads whole goes through these two NIFs, so tracing
  # them in every process counts each read of a file's contents. Reading one file
  # after the search is the control that the count sees reads at all.
  step "the user searches its files by name", context do
    Mc.ensure(HalC2.Workspace)
    home = context.home

    CallTrace.calls(
      [{:prim_file, :open_nif, 2}, {:prim_file, :read_file_nif, 1}],
      [:_],
      :all,
      :local
    )

    {searched, context} =
      World.call(context, "projects.searchEntries", %{
        "cwd" => home,
        "query" => "report",
        "kind" => "file",
        "limit" => 50
      })

    {read, context} =
      World.call(context, "projects.readFile", %{"cwd" => home, "relativePath" => "notes.txt"})

    CallTrace.delivered()

    assert {:ok, %{"entries" => entries}} = searched
    assert "Documents/report.txt" in Enum.map(entries, & &1["path"])
    assert {:ok, %{"contents" => "groceries\n"}} = read
    # The MC opens files by their real path (the scenario's folder may be reached
    # through a link).
    Map.put(context, :opened_under_home, opened_under(HalC2.Workspace.real(home)))
  end

  step "the MC does not read the contents of the files under the home folder", context do
    # The one read is the control's, after the search.
    assert context.opened_under_home == [
             Path.join(HalC2.Workspace.real(context.home), "notes.txt")
           ]

    context
  end

  # There is no OneDrive on Linux. A file kept only online is downloaded when its
  # contents are read, so no content read is no download: the stand-in under
  # `OneDrive/` was never opened.
  step "files kept only online are not downloaded", context do
    refute Enum.any?(context.opened_under_home, &String.contains?(&1, "/OneDrive/"))
    context
  end

  step "{string} contains {string}", %{args: [project, file]} = context do
    write(World.project(context, project).root, file, "export {};\n")
    context
  end

  step "a client searches files in {string} for {string}", %{args: [project, query]} = context do
    search_entries(context, project, query, "files", 50)
  end

  step "the matches include {string}", %{args: [path]} = context do
    assert path in context.listing, inspect(context.listing)
    context
  end

  # Upstream #36588. The file is one the outer repository ignores, so only its whole path
  # names it.
  step "an ignored nested worktree has a newline in its directory name", context do
    root = World.project(context).root
    World.put_os_env("GIT_CONFIG_GLOBAL", "/dev/null")
    write(root, ".gitignore", "trees/\n")
    commit(root)
    git(root, ["worktree", "add", "-q", "-b", "nested", "trees/one\ntwo"])

    for name <- ["new.txt", "shot.png"],
        do: write(root, "trees/one\ntwo/src/#{name}", contents(name))

    Map.put(
      context,
      :exact_paths,
      for(name <- ["new.txt", "shot.png"], do: "trees/one\ntwo/src/#{name}")
    )
  end

  step "the user looks up a file by its exact project path", context do
    Enum.reduce(context.exact_paths, Map.put(context, :looked_up, []), fn path, context ->
      context = search_entries(context, nil, path, "files", 50)
      update_in(context.looked_up, &(&1 ++ [{path, context.listing}]))
    end)
  end

  # A thread's link opens the path the search answers with, and `@` attaches it: a text
  # file by its path, an image by its bytes.
  step "the file can be attached or opened from a thread link", context do
    for {path, found} <- context.looked_up, do: assert(found == [path])
    [text, image] = for {_path, [found]} <- context.looked_up, do: found
    input = %{"cwd" => World.project(context).root}

    {read, context} =
      World.call(context, "projects.readFile", Map.put(input, "relativePath", text))

    assert {:ok, %{"relativePath" => ^text, "contents" => "export {};\n"}} = read

    {read, context} =
      World.call(
        context,
        "projects.readFile",
        Map.merge(input, %{"relativePath" => image, "encoding" => "base64"})
      )

    assert {:ok, %{"contents" => bytes}} = read
    assert Base.decode64!(bytes) == contents(image)
    context
  end

  # Upstream #24578.
  step "the project has file and directory aliases matching {string} and an ignored alias",
       %{args: [name]} = context do
    root = World.project(context).root
    write(root, "real/inner-#{name}.txt", "export {};\n")
    write(root, "target.txt", "export {};\n")
    write(root, ".gitignore", "#{name}-ignored\n")
    File.ln_s!("target.txt", Path.join(root, "#{name}-file"))
    File.ln_s!("real", Path.join(root, "#{name}-folder"))
    File.ln_s!("target.txt", Path.join(root, "#{name}-ignored"))
    context
  end

  # The Files panel sends what is typed, a mention in the composer its `@` too.
  step "the user searches for {string} in Files or with @", %{args: [query]} = context do
    Mc.ensure(HalC2.Workspace)

    Enum.reduce([query, "@" <> query], Map.put(context, :searches, []), fn query, context ->
      {reply, context} =
        World.call(context, "projects.searchEntries", %{
          "cwd" => World.project(context).root,
          "query" => query,
          "limit" => 50
        })

      assert {:ok, %{"entries" => entries}} = reply
      update_in(context.searches, &(&1 ++ [for(e <- entries, do: {e["path"], e["kind"]})]))
    end)
  end

  step "each visible alias appears once with its target's kind", context do
    assert [_, _] = context.searches

    for found <- context.searches do
      aliases = Enum.filter(found, fn {path, _kind} -> path =~ ~r/^link/ end)
      assert Enum.sort(aliases) == [{"link-file", "file"}, {"link-folder", "directory"}]
    end

    context
  end

  step "the search does not descend through directory aliases", context do
    for found <- context.searches do
      paths = Enum.map(found, &elem(&1, 0))
      # The file in the folder is found where it is, and only there.
      assert Enum.filter(paths, &(&1 =~ "inner")) == ["real/inner-link.txt"]
    end

    context
  end

  # One project for each, as a `core.excludesFile` takes the place of the global file, and
  # files only that one ignores. The user's git settings are the scenario's own.
  step "a repository ignores untracked files through {string}, {string}, or the global git ignore file",
       %{args: [".git/info/exclude" = exclude, "core.excludesFile" = setting]} = context do
    home = Host.home(context)
    World.put_os_env("XDG_CONFIG_HOME", Path.join(home, ".config"))
    World.put_os_env("GIT_CONFIG_GLOBAL", Path.join(home, ".gitconfig"))
    write(home, ".config/git/ignore", "global-*.txt\n")
    write(home, "rules", "setting-*.txt\n")

    names = ["exclude", "setting", "global"]
    context = Enum.reduce(names, context, &World.create_project(&2, &1))
    roots = for name <- names, do: World.project(context, name).root
    [by_exclude, by_setting, _by_global] = roots
    # An empty setting is no file at all, so this one has only its `info/exclude`.
    git(by_exclude, ["config", setting, ""])
    write(by_exclude, exclude, "exclude-*.txt\n")
    git(by_setting, ["config", setting, Path.join(home, "rules")])

    for {name, root} <- Enum.zip(names, roots) do
      for n <- 1..20, do: write(root, "src/#{name}-#{n}.txt", "needle\n")
      for name <- ["seen-1.txt", "seen-2.txt"], do: write(root, "src/#{name}", "needle\n")
    end

    Map.merge(context, %{looked_in: roots, visible: ["src/seen-1.txt", "src/seen-2.txt"]})
  end

  step "a repository ignores the folder of a project in it, which has tracked and untracked files and a {string}",
       %{args: [dependencies]} = context do
    World.put_os_env("GIT_CONFIG_GLOBAL", "/dev/null")
    context = World.create_project(context, "home")
    home = World.project(context, "home").root
    root = Path.join(home, "site")
    write(root, "src/tracked.txt", "needle\n")
    commit(home)
    write(home, ".gitignore", "*\n")
    write(root, "src/untracked.txt", "needle\n")
    for n <- 1..20, do: write(root, "src/#{dependencies}/dep/#{n}.txt", "needle\n")
    context = World.create_project(context, "site", %{"workspaceRoot" => root})
    Map.merge(context, %{looked_in: [root], visible: ["src/tracked.txt", "src/untracked.txt"]})
  end

  step "a repository on Linux or macOS contains a file or directory whose name includes a literal backslash",
       context do
    # One of its own: the files "shop" holds would share the page.
    context = World.create_project(context, "names")
    root = World.project(context, "names").root
    visible = ["src/in\\folder/seen.txt", "src/with\\backslash.txt"]
    for path <- visible, do: write(root, path, "needle\n")
    Map.merge(context, %{looked_in: [root], visible: visible})
  end

  # Everything under "src" by each way there is to ask, a page just large enough for what
  # should be there. Contents are read by ripgrep, and by git where it is not installed.
  step "a client lists files, searches filenames, or searches file contents", context do
    Mc.ensure(HalC2.Workspace)
    page = %{"query" => "src/", "kind" => "file", "limit" => length(context.visible)}
    contents = %{"query" => "needle", "limit" => length(context.visible)}

    asked = [
      {"projects.listEntries", %{}, "rg"},
      {"projects.searchEntries", page, "rg"},
      {"projects.searchContents", contents, "rg"},
      {"projects.searchContents", contents, "rg-not-installed"}
    ]

    ExUnit.Callbacks.on_exit(fn -> Application.delete_env(:hal_c2, :ripgrep) end)

    for(root <- context.looked_in, ask <- asked, do: {root, ask})
    |> Enum.reduce(Map.put(context, :answers, []), fn {root, {method, input, rg}}, context ->
      Application.put_env(:hal_c2, :ripgrep, rg)
      {reply, context} = World.call(context, method, Map.put(input, "cwd", root))
      assert {:ok, %{"truncated" => truncated} = answer} = reply

      paths =
        for %{"path" => "src/" <> _ = path} = found <- answer["entries"] || answer["matches"],
            found["kind"] != "directory",
            do: path

      update_in(context.answers, &[{{root, method, rg}, Enum.sort(paths), truncated} | &1])
    end)
  end

  step "those ignored untracked files are excluded and do not crowd out visible results when paging",
       context do
    assert length(context.answers) == 12

    for {asked, paths, truncated} <- context.answers,
        do: assert({asked, paths, truncated} == {asked, context.visible, false})

    context
  end

  # A page is just large enough for them, so one of the others would take the place of one.
  step "the project's tracked and untracked files are all found, and none in {string}", context do
    assert length(context.answers) == 4

    for {asked, paths, truncated} <- context.answers,
        do: assert({asked, paths, truncated} == {asked, context.visible, false})

    context
  end

  step "the returned path keeps the literal backslash instead of rewriting it to a forward slash",
       context do
    assert length(context.answers) == 4

    for {asked, paths, _} <- context.answers,
        do: assert({asked, paths} == {asked, context.visible})

    context
  end

  # Upstream #36273. What reads a changed file here is the listing the next search asks for
  # and the content search itself, so both programs hold what they read.
  step "the file watcher is reading a large changed file", context do
    root = World.project(context, "shop").root
    context = context |> World.create_thread("Another thread", "shop") |> listed("shop")
    write(root, "src/large.ts", String.duplicate("// a large cart\n", 50_000))
    HalC2.Workspace.invalidate(root)
    held = Mc.tmp_dir(context.mc, "held")

    Map.merge(context, %{
      git_gate: HeldCommand.hold(held, :git_command, "git", "--others"),
      rg_gate: HeldCommand.hold(held, :ripgrep, "rg", "--json")
    })
  end

  step "the user starts a file search and opens another thread", context do
    client = ask(World.client(context), context, 71, "projects.searchEntries", "large")
    git = HeldCommand.await_held(context.git_gate)
    client = ask(client, context, 72, "projects.searchContents", "a large cart")
    rg = HeldCommand.await_held(context.rg_gate)

    client =
      Mc.sub(client, 73, %{
        "type" => "stream",
        "environment" => context.mc.environment,
        "stream" => World.thread_id(context, "Another thread")
      })

    context |> World.put_client(client) |> Map.put(:held_reads, [git, rg])
  end

  step "the thread opens before the watcher finishes", context do
    ended? = &(&1["id"] == 73 and &1["t"] in ["live", "error"])
    {last, before, client} = WsClient.recv_until(World.client(context), ended?)
    assert last["t"] == "live", inspect(last)
    refute Enum.any?(before, &(&1["id"] in [71, 72])), "a search ended while its read was held"

    # Both were still reading: they answer once they may.
    Enum.each(context.held_reads, &HeldCommand.let_go/1)
    found = &(Mc.reply?(&1).(&2) and &2["result"] != nil)
    {_, client} = Mc.await_all(client, [&found.(71, &1), &found.(72, &1)])
    World.put_client(context, client)
  end

  # Upstream #35059. An editor's save replaces the file, so the listing that reads the folder
  # in between does not see it, and then hangs with that.
  step "a changed file in {string} hangs while being read", %{args: [project]} = context do
    root = World.project(context, project).root
    context = listed(context, project)
    File.rm!(Path.join(root, "src/cart.ts"))
    HalC2.Workspace.invalidate(root)
    held = Mc.tmp_dir(context.mc, "held")
    Map.put(context, :git_gate, HeldCommand.hold(held, :git_command, "git", "--others"))
  end

  step "the search watcher refreshes that file and a client sends another request to the MC",
       context do
    client = ask(World.client(context), context, 71, "projects.searchEntries", "cart")
    held = HeldCommand.await_held(context.git_gate)
    notes = %{"cwd" => World.project(context).root, "relativePath" => "docs/shopping-cart.md"}
    client = Mc.rpc(client, context.mc.environment, 72, "projects.readFile", notes)
    context |> World.put_client(client) |> Map.put(:held_reads, [held])
  end

  step "the MC answers the other request without waiting for the stalled read", context do
    {reply, before, client} = WsClient.recv_until(World.client(context), Mc.reply?(72))
    assert reply["result"]["contents"] =~ "shopping cart"
    refute Enum.any?(before, &(&1["id"] == 71)), "the search ended while its read was held"
    World.put_client(context, client)
  end

  step "a later save of that file replaces the stalled read's index entry", context do
    root = World.project(context).root
    saved = %{"cwd" => root, "relativePath" => "src/cart.ts", "contents" => "export {};\n"}
    {{:ok, _}, context} = World.call(context, "projects.writeFile", saved)
    Enum.each(context.held_reads, &HeldCommand.let_go/1)
    {stalled, client} = Mc.await(World.client(context), Mc.reply?(71))
    refute "src/cart.ts" in Enum.map(stalled["result"]["entries"], & &1["path"])

    context = context |> World.put_client(client) |> search_entries("shop", "cart", "files", 50)
    assert "src/cart.ts" in context.listing, inspect(context.listing)
    context
  end

  # The project's files as git lists them, known to the MC, whose searches from here on wait
  # for a newer list however long it takes.
  defp listed(context, project) do
    root = World.project(context, project).root
    World.put_os_env("GIT_CONFIG_GLOBAL", "/dev/null")
    git(root, ~w(init -q))
    World.put_app_env(:workspace_rescan_wait_ms, 60_000)
    search_entries(context, project, "cart", "files", 50)
  end

  # Sends a search of "shop" as request `id`, without waiting for its answer.
  defp ask(client, context, id, method, query) do
    input = %{"cwd" => World.project(context, "shop").root, "query" => query, "limit" => 50}
    Mc.rpc(client, context.mc.environment, id, method, input)
  end

  defp commit(root) do
    git(root, ~w(add -A))
    git(root, ~w(-c user.name=t -c user.email=t@example.com commit -qm files --allow-empty))
  end

  defp git(root, args),
    do: assert({_, 0} = System.cmd("git", args, cd: root, stderr_to_stdout: true))

  # The paths under `dir` the trace saw opened or read, in order.
  defp opened_under(dir) do
    receive do
      {:trace, _pid, :call, {:prim_file, _nif, [name | _]}} ->
        path = name |> IO.iodata_to_binary() |> String.trim_trailing(<<0>>)
        rest = opened_under(dir)
        if String.starts_with?(path, dir <> "/"), do: [path | rest], else: rest
    after
      0 -> []
    end
  end

  # The notes mention a call to `cart(`, so a literal search for it has a match.
  defp contents("docs/" <> _), do: "Call cart(items) to fill the shopping cart.\n"

  defp contents(file),
    do: if(Path.extname(file) == ".png", do: <<137, 80, 78, 71, 0>>, else: "export {};\n")

  defp write(root, file, contents) do
    path = Path.join(root, file)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, contents)
  end

  defp search_entries(context, project, query, kind, limit) do
    Mc.ensure(HalC2.Workspace)

    input =
      case kind do
        "files" -> %{"kind" => "file"}
        "folders" -> %{"kind" => "directory"}
        "image files" -> %{"imageOnly" => true}
      end

    {reply, context} =
      World.call(
        context,
        "projects.searchEntries",
        Map.merge(input, %{
          "cwd" => World.project(context, project).root,
          "query" => query,
          "limit" => limit
        })
      )

    assert {:ok, %{"entries" => entries}} = reply

    Map.merge(context, %{
      reply: reply,
      search_kind: kind,
      listing: Enum.map(entries, & &1["path"])
    })
  end

  defp search_contents(context, project, query, options) do
    Mc.ensure(HalC2.Workspace)

    {reply, context} =
      World.call(
        context,
        "projects.searchContents",
        Map.merge(options, %{"cwd" => World.project(context, project).root, "query" => query})
      )

    matches =
      case reply do
        {:ok, %{"matches" => matches}} -> matches
        {:error, _message, _details} -> []
      end

    Map.merge(context, %{
      reply: reply,
      matches: matches,
      listing: matches |> Enum.map(& &1["path"]) |> Enum.uniq()
    })
  end
end

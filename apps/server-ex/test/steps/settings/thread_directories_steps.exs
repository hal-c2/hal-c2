defmodule HalC2.Steps.Settings.ThreadDirectories do
  @moduledoc """
  Steps for the directories a thread registered in `features/settings/storage.feature`
  (`HalC2.ThreadDirectories`). The registered directories are made in a folder of the
  scenario's own under the system's temporary folder, `context.outside`: everything under
  the MC's home is refused. The machine's own folders the steps name (the user's home, the
  installed MC's data) are stood in for by folders there.
  """
  use Cucumber.StepDefinition

  import ExUnit.Assertions

  alias HalC2.ThreadDirectories
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @thread "build"

  # --- registering -------------------------------------------------------------------

  step ~s(a thread "build" whose agent is at work in a worktree), context do
    context |> outside() |> World.worktree_thread(@thread) |> at_work(@thread)
  end

  step ~s(a thread "build" whose agent registered a directory with a file in it), context do
    context
    |> outside()
    |> World.create_project("api")
    |> World.create_thread(@thread)
    |> at_work(@thread)
    |> directory(%{"app.o" => "built"})
    |> registered(@thread)
  end

  step "its agent registers a directory holding 3 files of 1,000 bytes", context do
    file = String.duplicate("x", 1_000)
    files = %{"a.o" => file, "b.o" => file, "deps/c.o" => file}
    context |> directory(files) |> registered(@thread)
  end

  step "the thread's directories are its worktree, its temporary folder and the registered one",
       context do
    # As a launch makes it, for the agent's `$TMPDIR`.
    temporary = HalC2.Scratch.thread_dir(World.thread_id(context, @thread))
    File.mkdir_p!(temporary)

    assert %{"directories" => listed, "totalBytes" => total} = list(context, @thread)

    assert Enum.map(listed, &{&1["kind"], &1["path"]}) == [
             {"worktree", real(context.worktree.path)},
             {"temporary", real(temporary)},
             {"registered", context.directory}
           ]

    assert Enum.all?(listed, &(&1["threadId"] == World.thread_id(context, @thread)))
    assert total == listed |> Enum.map(& &1["sizeBytes"]) |> Enum.sum()
    context
  end

  step "the registered one's size counts at least those 3,000 bytes", context do
    assert %{"sizeBytes" => size} = entry(context)
    assert size >= 3_000
    context
  end

  step "registering it again changes nothing", context do
    before = HalC2.ThreadDirectories.all()
    registered(context, @thread)
    assert HalC2.ThreadDirectories.all() == before
    context
  end

  step "its agent takes the registration back", context do
    assert {:ok, %{"registered" => false}} =
             World.mcp_tool(context, @thread, "hal_c2_directory_unregister", %{
               "path" => context.directory
             })

    context
  end

  step ~r/^(?:the directory|it) is no longer among the thread's directories$/, context do
    assert entry(context) == nil
    context
  end

  step("the directory still holds its file", context, do: kept(context))

  # --- what may not be registered ------------------------------------------------------

  step ~r/^its agent tries to register (?<directory>.+)$/, %{args: [name]} = context do
    {context, path} = refused_place(context, name)
    before = HalC2.ThreadDirectories.all()
    result = World.mcp_tool(context, @thread, "hal_c2_directory_register", %{"path" => path})
    Map.merge(context, %{result: result, before: before})
  end

  step ~r/^the registration is refused because (?<reason>.+)$/, %{args: [reason]} = context do
    assert {:error, "invalid_request", message} = context.result
    assert message =~ "was not registered: #{reason}."
    context
  end

  step "nothing is registered", context do
    assert HalC2.ThreadDirectories.all() == context.before
    assert HalC2.ThreadDirectories.of(World.thread_id(context, @thread)) == []
    context
  end

  # --- the rule ------------------------------------------------------------------------

  step ~r/^the user turn(?:ed|s) on deleting registered directories$/, context do
    context =
      World.update_settings(context, %{"storageCleanup" => %{"threadDirectoriesOnMerge" => true}})

    # A changed rule sweeps inside the running sweeper: a call queued behind it returns
    # once that is done.
    if Process.whereis(HalC2.StorageCleanup),
      do: :sys.get_state(HalC2.StorageCleanup, :infinity)

    context
  end

  step ~s(an idle thread "build" with a registered directory, a merged pull request and a closed one),
       context do
    context =
      context
      |> outside()
      |> World.create_project("api")
      |> World.create_thread(@thread)
      |> World.patch_thread(@thread, %{"pullRequests" => [link(1, "merged"), link(2, "closed")]})
      |> World.add_run(@thread, "running", nil, %{"id" => "run-build"})
      |> directory(%{"app.o" => "built", "deps/lib.o" => "library"})
      |> registered(@thread)
      |> World.end_run(@thread, "run-build")

    World.create_thread(context, "reader")
  end

  step "a third linked pull request is open", context do
    links = [link(1, "merged"), link(2, "closed"), link(3, "open")]
    World.patch_thread(context, @thread, %{"pullRequests" => links})
  end

  step(
    "the thread has no linked pull request",
    context,
    do: World.patch_thread(context, @thread, %{"pullRequests" => []})
  )

  step("the thread's agent is at work", context, do: at_work(context, @thread))

  step "the thread waits on a background command", context do
    context =
      World.add_item(context, @thread, "item-wait", "command_execution", "run-build", %{
        "status" => "running",
        "completedAt" => nil,
        "input" => "cargo build",
        "awaited" => true
      })

    World.await_row(
      World.thread_id(context, @thread),
      &match?([_], &1["pendingBackgroundTasks"])
    )

    context
  end

  step "a subagent of the thread is at work", context do
    id = World.thread_id(context, @thread)

    lineage = %{
      "parentThreadId" => id,
      "relationshipToParent" => "subagent",
      "rootThreadId" => id
    }

    context
    |> World.create_thread("subagent")
    |> World.patch_thread("subagent", %{"lineage" => lineage})
    |> at_work("subagent")
  end

  step "a terminal is open in the directory", context do
    World.open_terminal(World.thread_id(context, "reader"), Path.join(context.directory, "deps"))
    context
  end

  step "the directory is a git checkout with changes", context do
    repository(context.directory)
    File.write!(Path.join(context.directory, "app.o"), "built again")
    put_in(context.files[Path.join(context.directory, "app.o")], "built again")
  end

  step "the directory holds a git checkout with a commit not pushed anywhere", context do
    checkout = Path.join(context.directory, "checkout")
    File.mkdir_p!(checkout)
    File.write!(Path.join(checkout, "work.txt"), "work")
    repository(checkout)
    put_in(context.files[Path.join(checkout, "work.txt")], "work")
  end

  step "another directory took its place", context do
    File.rename!(context.directory, context.directory <> "-moved")
    write(context.directory, %{"other.txt" => "another's"})
    Map.put(context, :files, %{Path.join(context.directory, "other.txt") => "another's"})
  end

  step "a link took its place", context do
    moved = context.directory <> "-moved"
    File.rename!(context.directory, moved)
    File.ln_s!(moved, context.directory)
    context
  end

  step(
    "the folder holding it became a project",
    context,
    do: World.create_project(context, "outside", %{"workspaceRoot" => context.outside})
  )

  step "the directory holds a link to a folder outside it", context do
    target = Path.join(context.outside, "elsewhere")
    write(target, %{"notes.txt" => "keep me"})
    File.ln_s!(target, Path.join(context.directory, "link"))
    File.ln_s!(Path.join(target, "notes.txt"), Path.join(context.directory, "deps/notes.txt"))
    Map.put(context, :spared, %{Path.join(target, "notes.txt") => "keep me"})
  end

  step "a folder beside it that no thread registered", context do
    beside = Path.join(context.outside, "beside")
    write(beside, %{"cache.bin" => "whose?"})

    Map.merge(context, %{
      beside: beside,
      spared: %{Path.join(beside, "cache.bin") => "whose?"}
    })
  end

  # --- what the list says and the sweep does ---------------------------------------------

  step "an agent asks about both folders", context do
    assert {:ok, %{"directories" => listed}} =
             World.mcp_tool(context, "reader", "hal_c2_directory_list", %{
               "paths" => [context.directory, context.beside]
             })

    Map.put(context, :listed, listed)
  end

  step "the registered one will go, and the one beside it is unknown and will not", context do
    assert [registered, beside] = context.listed
    assert %{"kind" => "registered", "willGo" => true, "keptBecause" => nil} = registered
    assert registered["path"] == context.directory
    assert registered["threadId"] == World.thread_id(context, @thread)
    assert %{"kind" => "unknown", "willGo" => false, "path" => path} = beside
    assert path == context.beside
    refute Map.has_key?(beside, "threadId")
    context
  end

  step "the registered directory is deleted", context do
    assert File.lstat(context.directory) == {:error, :enoent}
    # Only it: the folder it was in stays.
    assert File.dir?(context.outside)
    context
  end

  step("the registered directory is kept with its files", context, do: kept(context))

  step ~r/^the folder (?:outside|beside) it still holds its files$/, context do
    assert_files(context.spared)
    context
  end

  step ~r/^the list says it stays because (?<reason>.+)$/, %{args: [reason]} = context do
    assert %{"willGo" => false, "keptBecause" => said} = entry(context)
    assert said =~ reason
    context
  end

  # --- what clients are told ------------------------------------------------------------

  step "one registered directory that will go and one with an open pull request", context do
    context = context |> outside() |> World.create_project("api")

    context =
      for {thread, state} <- [{@thread, "merged"}, {"review", "open"}], reduce: context do
        context ->
          dir = Path.join(context.outside, thread)
          write(dir, %{"app.o" => String.duplicate("x", 5_000)})

          context
          |> World.create_thread(thread)
          |> World.patch_thread(thread, %{"pullRequests" => [link(1, state)]})
          |> World.add_run(thread, "running", nil, %{"id" => "run-#{thread}"})
          |> registered(thread, dir)
          |> World.end_run(thread, "run-#{thread}")
      end

    World.update_settings(context, %{"storageCleanup" => %{"threadDirectoriesOnMerge" => true}})
  end

  step("a client asks for the registered directories", context, do: ask(context, %{}))

  step "a client asks for the thread's directories", context do
    ask(context, %{"threadId" => World.thread_id(context, @thread)})
  end

  step "each comes with its thread, and as not measured yet", context do
    assert %{"measuring" => true, "directories" => directories} = context.answer
    refute Map.has_key?(context.answer, "totalBytes")

    assert Enum.sort(for(entry <- directories, do: {entry["path"], entry["threadId"]})) ==
             for(
               thread <- [@thread, "review"],
               do: {Path.join(context.outside, thread), World.thread_id(context, thread)}
             )

    for entry <- directories, key <- ["sizeBytes", "measuredAt"], do: refute(entry[key])
    context
  end

  step "only the one that stays is judged already, and says why", context do
    assert [goes, stays] = Enum.sort_by(context.answer["directories"], & &1["path"])
    refute Map.has_key?(goes, "willGo") or Map.has_key?(goes, "keptBecause")
    assert %{"willGo" => false, "keptBecause" => why} = stays
    assert why =~ "pull request"
    context
  end

  step "they have been measured and the client asks again", context do
    for _ <- context.answer["directories"] do
      assert_receive {:measuring, pid}, 30_000
      ref = Process.monitor(pid)
      send(pid, :go_on)
      assert_receive {:DOWN, ^ref, _, _, :normal}, 30_000
      :sys.get_state(HalC2.DirectorySizes)
    end

    ask(context, context.asked)
  end

  step "each has its size and whether it will go, as an agent is told", context do
    assert {:ok, %{"directories" => told}} =
             World.mcp_tool(context, "review", "hal_c2_directory_list", %{"allThreads" => true})

    said = &Map.new(&1, fn entry -> {entry["path"], said(entry)} end)
    assert %{"measuring" => false, "directories" => directories} = context.answer
    assert said.(directories) == said.(told)

    assert [{size, true, nil}, {size, false, why}] =
             said.(directories) |> Enum.sort() |> Enum.map(&elem(&1, 1))

    assert size >= 5_000 and why =~ "pull request"
    context
  end

  step "it gets the worktree and the registered directory, without a total", context do
    assert %{"measuring" => true, "directories" => directories} = context.answer
    refute Map.has_key?(context.answer, "totalBytes")

    assert for(entry <- directories, do: {entry["kind"], entry["path"]}) == [
             {"worktree", real(context.worktree.path)},
             {"registered", context.directory}
           ]

    context
  end

  step "the total is the size of both", context do
    assert %{"totalBytes" => total, "directories" => [%{"sizeBytes" => a}, %{"sizeBytes" => b}]} =
             context.answer

    assert a > 0 and b >= 3_000 and total == a + b
    assert total == list(context, @thread)["totalBytes"]
    context
  end

  # Asks as a client does, with each measurement held until a step lets it go on.
  defp ask(context, input) do
    World.put_app_env(:directory_measure, {__MODULE__, :measure, [self()]})
    Mc.ensure(HalC2.DirectorySizes)
    {answer, context} = World.call!(context, "hal-c2.threadDirectories", input)
    Map.merge(context, %{answer: answer, asked: input})
  end

  @doc false
  def measure(steps, directory, deadline) do
    send(steps, {:measuring, self()})

    receive do
      :go_on -> ThreadDirectories.measure(directory, deadline)
    end
  end

  defp said(entry), do: {entry["sizeBytes"], entry["willGo"], entry["keptBecause"]}

  # --- helpers ---------------------------------------------------------------------------

  # A real path, as registrations keep it. Removed with what is in it, and only it.
  defp outside(context) do
    name = "hal-c2-directories-#{System.pid()}-#{System.unique_integer([:positive])}"
    dir = Path.join(real(System.tmp_dir!()), name)
    File.mkdir!(dir)
    ExUnit.Callbacks.on_exit(fn -> File.rm_rf!(dir) end)
    Map.put(context, :outside, dir)
  end

  defp real(path) do
    {:ok, path} = HalC2.Paths.real(path)
    path
  end

  # The directory the scenario is about, with `files` (contents by relative path) in it.
  defp directory(context, files) do
    dir = Path.join(context.outside, "target")
    write(dir, files)
    files = Map.new(files, fn {name, content} -> {Path.join(dir, name), content} end)
    Map.merge(context, %{directory: dir, files: files})
  end

  defp write(dir, files) do
    for {name, content} <- files do
      path = Path.join(dir, name)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, content)
    end
  end

  defp registered(context, thread, path \\ nil) do
    path = path || context.directory

    assert {:ok, %{"path" => ^path, "registered" => true}} =
             World.mcp_tool(context, thread, "hal_c2_directory_register", %{"path" => path})

    context
  end

  defp at_work(context, thread), do: World.add_run(context, thread, "running")

  defp kept(context) do
    assert_files(context.files)
    context
  end

  defp assert_files(files) do
    for {path, content} <- files, do: assert(File.read(path) == {:ok, content})
  end

  defp list(context, thread) do
    args = %{"threadId" => World.thread_id(context, thread)}
    assert {:ok, listed} = World.mcp_tool(context, thread, "hal_c2_directory_list", args)
    listed
  end

  # What the thread's list says of the scenario's directory, nil when it is not on it.
  defp entry(context) do
    case Enum.filter(list(context, @thread)["directories"], &(&1["kind"] == "registered")) do
      [] ->
        nil

      [entry] ->
        assert entry["path"] == context.directory
        entry
    end
  end

  defp link(number, state) do
    %{
      "host" => "github.com",
      "repository" => "acme/api",
      "number" => number,
      "url" => "https://github.com/acme/api/pull/#{number}",
      "source" => "manual",
      "snapshot" => %{"state" => state}
    }
  end

  # `dir` with what is in it as the one commit of a repository without a remote.
  defp repository(dir) do
    World.git!(dir, ~w(init -q -b main))
    World.git!(dir, ~w(config user.email hal-c2@example.com))
    World.git!(dir, ~w(config user.name HAL-C2))
    World.git!(dir, ~w(add .))
    World.git!(dir, ~w(commit -q -m work))
  end

  # The place `name` stands for, made for it where the scenario can.
  defp refused_place(context, name) do
    outside = context.outside

    case name do
      "the root of the filesystem" ->
        {context, "/"}

      "the user's home folder" ->
        {context, user_home(outside)}

      "the folder holding the user's home folder" ->
        {context, Path.dirname(user_home(outside))}

      "the MC's data folder" ->
        {context, HalC2.Paths.data_dir()}

      "the installed MC's data folder" ->
        {context, made(Path.join(installed(outside), "hal-c2"))}

      "the folder holding the installed MC's folders" ->
        made(Path.join(installed(outside), "hal-c2"))
        {context, installed(outside)}

      "a mount point" ->
        {context, "/dev"}

      "a directory of another user" ->
        {context, "/usr/share"}

      "a file" ->
        File.write!(Path.join(outside, "file"), "")
        {context, Path.join(outside, "file")}

      "a relative path" ->
        {context, "target"}

      "a directory inside one another thread registered" ->
        shared = made(Path.join(outside, "shared"))

        {context
         |> World.create_thread("other")
         |> at_work("other")
         |> registered("other", shared), made(Path.join(shared, "mine"))}

      "a directory holding another thread's worktree" ->
        worktree = made(Path.join(outside, "trees/other"))

        {World.create_thread(context, "other", nil, %{"worktreePath" => worktree}),
         Path.dirname(worktree)}

      project ->
        root = made(Path.join(outside, "code/shop"))
        context = World.create_project(context, "shop", %{"workspaceRoot" => root})

        case project do
          "the project's checkout" ->
            {context, root}

          "the folder holding the project's checkout" ->
            {context, Path.dirname(root)}

          "a link to the project's checkout" ->
            File.ln_s!(root, Path.join(outside, "link"))
            {context, Path.join(outside, "link")}
        end
    end
  end

  defp made(path) do
    File.mkdir_p!(path)
    path
  end

  defp user_home(outside) do
    home = made(Path.join(outside, "people/ada"))
    World.put_env("HOME", home)
    home
  end

  defp installed(outside) do
    data = Path.join(outside, "share")
    World.put_env("XDG_DATA_HOME", data)
    data
  end
end

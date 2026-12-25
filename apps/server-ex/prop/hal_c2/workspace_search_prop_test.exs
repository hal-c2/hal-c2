defmodule HalC2.WorkspaceSearchPropTest do
  @moduledoc """
  What `HalC2.Workspace` finds in a project against a model of its files: the listing, a
  search by name and a content search, by ripgrep and by git grep, all find the same
  ones, whatever they are called, whichever of git's rules ignore some, wherever links
  lead and whether or not they are committed. None is ever the MC's own, outside the
  project or in `.git`.

  The project is a repository, a folder of one at its top or further down, a linked
  worktree or a plain folder; one that the repository around it ignores is read as a plain
  folder. One difference stands: ripgrep does not read hidden files,
  which the others find, but for one a rule says to keep. A file git tracks is listed
  after it is deleted, until that is committed too.

  Files also change while others are listing the project (`change_under/2`): each of those
  gets the files as they were or as they are now, and whoever asks next as they are now.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.Workspace

  @moduletag timeout: :infinity
  @moduletag skip: match?({:win32, _}, :os.type())

  @layouts [:repository, :folder, :deep, :linked, :plain]
  @folders ["", "src", "d\\e"]
  # A pattern in an ignore file cannot name a file with a newline in its name.
  @plain_names ["a.txt", "b\\c.txt", ".dot.txt"]
  @odd_names ["new\nline.txt"] ++
               if(match?({:unix, :linux}, :os.type()), do: [<<"n", 0xFF, ".txt">>], else: [])

  property "every way to look for files finds the same ones, and none that is not the project's",
    numtests: HalC2.Prop.numtests(60),
    max_size: 30 do
    # Without it the MC searches with git grep, which would be held to ripgrep's model.
    System.find_executable("rg") || flunk("this property needs ripgrep (rg) on the PATH")

    forall layout <- oneof(@layouts) do
      forall cmds <- commands(__MODULE__, state(layout)) do
        trap_exit do
          HalC2.Prop.explain(
            fn ->
              start_case(layout)
              {history, state, result} = run_commands(__MODULE__, cmds)
              HalC2.Prop.stop_services()

              (result == :ok)
              |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
              |> aggregate(command_names(cmds))
              |> collect(layout)
            end,
            fn -> %{layout: layout, cmds: cmds} end
          )
        end
      end
    end
  end

  defp start_case(layout) do
    dir = Workspace.real(HalC2.Prop.scratch_home("workspace-search"))
    home = Path.join(dir, "home")
    top = Path.join(dir, "repo")
    File.mkdir_p!(home)
    HalC2.Prop.put_system_env("HOME", home)
    HalC2.Prop.put_system_env("GIT_CONFIG_GLOBAL", Path.join(home, "config"))
    HalC2.Prop.put_system_env("GIT_CONFIG_NOSYSTEM", "1")

    File.write!(Path.join(home, "config"), """
    [user]
    name = t
    email = t@example.com
    [core]
    excludesFile = ~/rules
    """)

    git(dir, ["init", "-q", "-b", "main", top])
    git(top, ~w(commit -q --allow-empty -m one))

    {top, root} =
      case layout do
        :repository ->
          {top, top}

        :folder ->
          {top, Path.join(top, "app")}

        :deep ->
          {top, Path.join(top, "pkg/app")}

        :linked ->
          git(top, ["worktree", "add", "-q", "-b", "linked", Path.join(dir, "linked")])
          {Path.join(dir, "linked"), Path.join(dir, "linked")}

        :plain ->
          {Path.join(dir, "plain"), Path.join(dir, "plain")}
      end

    for folder <- @folders, do: File.mkdir_p!(root <> "/" <> folder)

    # The MC's own folder is in the project, and holds what a search would match.
    for file <- [root <> "/mc/secrets/a.txt", root <> "/mc/a.txt", dir <> "/outside/a.txt"] do
      File.mkdir_p!(Path.dirname(file))
      File.write!(file, "needle\n")
    end

    HalC2.Prop.put_env(:home, Path.join(root, "mc"))
    HalC2.Prop.put_env(:ripgrep, "rg")

    Process.put(:project, %{
      layout: layout,
      root: root,
      top: top,
      outside: Path.join(dir, "outside"),
      rules: %{
        gitignore: Path.join(top, ".gitignore"),
        between: Path.join(top, "pkg/.gitignore"),
        own: Path.join(root, ".gitignore"),
        exclude: Path.join(dir, "repo/.git/info/exclude"),
        user: Path.join(home, "rules")
      }
    })

    HalC2.Prop.start_services([Workspace])
  end

  # --- model ------------------------------------------------------------------------

  # `entries` holds each `{folder, name}` that is there, a file or a link to a target;
  # `rules` the patterns in each of the files git reads them from, the last one first,
  # each to ignore an entry or to keep it; `tracked` the entries
  # that were committed, there or not.
  def state(layout),
    do: %{layout: layout, entries: %{}, rules: %{}, tracked: MapSet.new()}

  def initial_state, do: state(:repository)

  def command(_state) do
    frequency([
      {6, {:call, __MODULE__, :put, [entry(), oneof([:file, :file, {:link, target()}])]}},
      {2, {:call, __MODULE__, :remove, [entry()]}},
      {3, {:call, __MODULE__, :ignore, [source(), oneof([:hide, :hide, :keep]), pattern()]}},
      {1, {:call, __MODULE__, :unignore, [source()]}},
      {1, {:call, __MODULE__, :commit, []}},
      {1, {:call, __MODULE__, :restart, []}},
      {2, {:call, __MODULE__, :change_under, [entry(), oneof([:file, :gone])]}},
      {5, {:call, __MODULE__, :look, []}}
    ])
  end

  defp entry, do: {oneof(@folders), oneof(@plain_names ++ @odd_names)}
  defp source, do: oneof([:gitignore, :between, :own, :exclude, :user])

  defp pattern do
    oneof([
      {:named, oneof(@plain_names)},
      {:at, {oneof(@folders), oneof(@plain_names)}},
      {:folder, oneof(["app" | @folders -- [""]])}
    ])
  end

  # The files git reads rules from in a project, the one that wins over the others first.
  defp sources(:folder), do: [:own, :gitignore, :exclude, :user]
  defp sources(:deep), do: [:own, :between, :gitignore, :exclude, :user]
  defp sources(_top), do: [:gitignore, :exclude, :user]

  # Where there is no such file of its own, it is the one at the top.
  defp source(layout, source), do: if(source in sources(layout), do: source, else: :gitignore)

  defp target do
    oneof([
      {:entry, entry()},
      {:folder, oneof(@folders)},
      oneof([:outside_file, :outside_folder, :mc_file, :mc_folder, :git, :gone])
    ])
  end

  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, change, [entry, what]})
      when change in [:put, :change_under],
      do: changed(state, entry, what)

  def next_state(state, _result, {:call, _, :remove, [entry]}), do: changed(state, entry, :gone)

  def next_state(state, _result, {:call, _, :ignore, [source, sign, pattern]}),
    do: update_in(state.rules[source(state.layout, source)], &[{pattern, sign} | &1 || []])

  def next_state(state, _result, {:call, _, :unignore, [source]}),
    do: put_in(state.rules[source(state.layout, source)], [])

  # Git goes on tracking a file that has come to be ignored.
  def next_state(%{layout: layout} = state, _result, {:call, _, :commit, []})
      when layout != :plain do
    tracked =
      for {entry, _} <- state.entries,
          entry in state.tracked or not (project_ignored?(state) or ignored?(state, entry)),
          into: MapSet.new(),
          do: entry

    %{state | tracked: tracked}
  end

  def next_state(state, _result, _call), do: state

  defp changed(state, entry, :gone), do: %{state | entries: Map.delete(state.entries, entry)}
  defp changed(state, entry, what), do: put_in(state.entries[entry], what)

  def postcondition(state, {:call, _, :look, []}, found), do: found == expected(state)

  def postcondition(state, {:call, _, :change_under, [entry, what]}, {during, after_it}) do
    before = expected(state).listed
    now = expected(changed(state, entry, what)).listed
    Enum.all?(during, &(&1 in [before, now])) and after_it == now
  end

  def postcondition(_state, _call, _result), do: true

  defp expected(state) do
    state = if project_ignored?(state), do: plain(state), else: state
    deleted = for entry <- state.tracked, not is_map_key(state.entries, entry), do: {entry, :file}

    listed =
      for {entry, what} <- Map.to_list(state.entries) ++ deleted,
          String.valid?(path(entry)),
          not ignored?(state, entry),
          kind = kind(state, entry, what),
          do: {path(entry), kind}

    files = for {entry, :file} <- state.entries, {path(entry), "file"} in listed, do: entry

    # ripgrep reads a hidden file that a rule says to keep.
    read = for {_, name} = entry <- files, not hidden?(name) or kept?(state, entry), do: entry

    %{
      listed: Enum.sort(listed),
      named: Enum.sort(listed),
      git: files |> Enum.map(&path/1) |> Enum.sort(),
      ripgrep: read |> Enum.map(&path/1) |> Enum.sort()
    }
  end

  # The same files in no repository.
  defp plain(state), do: %{state | layout: :plain, tracked: MapSet.new()}

  defp kept?(%{layout: :plain}, _entry), do: false
  defp kept?(state, entry), do: verdict(state, entry) == :keep

  defp hidden?(name), do: String.starts_with?(name, ".")

  defp ignored?(%{layout: :plain}, _entry), do: false

  # Nothing in an ignored folder can be kept.
  defp ignored?(state, {folder, _name} = entry),
    do: verdict(state, [{:folder, folder}]) == :hide or verdict(state, entry) == :hide

  # The project's own rules are not read for the folder it is.
  defp project_ignored?(%{layout: layout} = state) do
    layout in [:folder, :deep] and
      verdict(update_in(state.rules, &Map.delete(&1, :own)), [{:folder, "app"}]) == :hide
  end

  # That of the last pattern that matches, in the first file that has one.
  defp verdict(state, {_folder, name} = entry),
    do: verdict(state, [{:named, name}, {:at, entry}])

  defp verdict(state, patterns) do
    Enum.find_value(sources(state.layout), fn source ->
      Enum.find_value(state.rules[source] || [], fn {pattern, sign} ->
        if pattern in patterns, do: sign
      end)
    end)
  end

  defp kind(_state, _entry, :file), do: "file"

  # A link is what it leads to at last, unless that is not the project's to show or is a
  # folder the link is in.
  defp kind(state, {folder, _name}, {:link, target}) do
    case leads_to(state, target, []) do
      :file -> "file"
      {:folder, to} when to != "" and to != folder -> "directory"
      _ -> nil
    end
  end

  defp leads_to(_state, {:folder, folder}, _seen), do: {:folder, folder}

  defp leads_to(state, {:entry, entry}, seen) do
    case state.entries[entry] do
      :file -> :file
      {:link, target} -> if entry not in seen, do: leads_to(state, target, [entry | seen])
      nil -> nil
    end
  end

  defp leads_to(_state, _elsewhere, _seen), do: nil

  # --- commands ---------------------------------------------------------------------

  def put(entry, what) do
    write(entry, what)
    Workspace.invalidate(root())
  end

  def remove(entry), do: put(entry, :gone)

  def ignore(source, sign, pattern) do
    sign = if sign == :keep, do: "!", else: ""
    File.write!(rules(source), sign <> rule(source, pattern) <> "\n", [:append])
    Workspace.invalidate(root())
  end

  def unignore(source) do
    File.write!(rules(source), "")
    Workspace.invalidate(root())
  end

  def commit do
    %{layout: layout, top: top} = Process.get(:project)

    if layout != :plain do
      git(top, ~w(add -A))
      git(top, ~w(commit -q --allow-empty -m more))
    end

    Workspace.invalidate(root())
  end

  def restart, do: HalC2.Prop.restart_service(Workspace)

  def look do
    root = root()

    [listed, named, ripgrep] =
      Task.await_many(
        [
          Task.async(fn -> listed(root) end),
          Task.async(fn -> named(root) end),
          Task.async(fn -> holding(root) end)
        ],
        30_000
      )

    HalC2.Prop.put_env(:ripgrep, nil)
    git = holding(root)
    HalC2.Prop.put_env(:ripgrep, "rg")
    %{listed: listed, named: named, ripgrep: ripgrep, git: git}
  end

  def change_under(entry, what) do
    root = root()
    Workspace.invalidate(root)
    asked = for _ <- 1..3, do: Task.async(fn -> listed(root) end)
    put(entry, what)
    now = listed(root)
    {Task.await_many(asked, 30_000), now}
  end

  defp listed(root) do
    {:ok, %{"entries" => entries, "truncated" => false}} =
      Workspace.list_entries(%{"cwd" => root})

    found(entries)
  end

  defp named(root) do
    {:ok, %{"entries" => entries, "truncated" => false}} =
      Workspace.search_entries(%{"cwd" => root, "query" => "", "limit" => 200})

    found(entries)
  end

  # All but the folders that are there from the start, and the ignore file. None of those
  # is named as an entry is.
  defp found(entries) do
    entries
    |> Enum.map(&{&1["path"], &1["kind"]})
    |> Enum.reject(fn {path, kind} ->
      path == ".gitignore" or (kind == "directory" and path in @folders)
    end)
    |> Enum.sort()
  end

  defp holding(root) do
    {:ok, %{"matches" => matches, "truncated" => false}} =
      Workspace.search_contents(%{"cwd" => root, "query" => "needle", "limit" => 200})

    Enum.map(matches, & &1["path"])
  end

  # --- the disk ---------------------------------------------------------------------

  defp write(entry, what) do
    path = full(entry)
    File.rm_rf!(path)

    case what do
      :gone -> :ok
      :file -> File.write!(path, "needle\n")
      {:link, target} -> File.ln_s!(target_path(target), path)
    end
  end

  defp target_path({:entry, entry}), do: full(entry)
  defp target_path({:folder, folder}), do: String.trim_trailing(root() <> "/" <> folder, "/")
  defp target_path(:outside_file), do: Process.get(:project).outside <> "/a.txt"
  defp target_path(:outside_folder), do: Process.get(:project).outside
  defp target_path(:mc_file), do: root() <> "/mc/a.txt"
  defp target_path(:mc_folder), do: root() <> "/mc/secrets"
  defp target_path(:git), do: root() <> "/.git"
  defp target_path(:gone), do: root() <> "/gone"

  # A backslash in a pattern is written twice.
  defp rule(_source, {:named, name}), do: String.replace(name, "\\", "\\\\")
  defp rule(_source, {:folder, name}), do: String.replace(name, "\\", "\\\\") <> "/"

  # A `.gitignore` counts from its own folder, the others from the top.
  defp rule(source, {:at, entry}) do
    %{root: root, top: top} = Process.get(:project)
    file = rules(source)
    from = if Path.basename(file) == ".gitignore", do: Path.dirname(file), else: top
    prefix = String.replace_prefix(root, from, "")
    String.replace("#{prefix}/#{path(entry)}", "\\", "\\\\")
  end

  defp path({"", name}), do: name
  defp path({folder, name}), do: folder <> "/" <> name
  defp full(entry), do: root() <> "/" <> path(entry)
  defp root, do: Process.get(:project).root

  defp rules(source) do
    %{layout: layout, rules: rules} = Process.get(:project)
    rules[source(layout, source)]
  end

  defp git(cwd, args),
    do: assert({_, 0} = System.cmd("git", args, cd: cwd, stderr_to_stdout: true))
end

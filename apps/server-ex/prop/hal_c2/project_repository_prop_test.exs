defmodule HalC2.ProjectRepositoryPropTest do
  @moduledoc """
  The repository a checkout is grouped under (`HalC2.Projects.repository_identity/1`),
  whatever remotes it has: the one `gh repo set-default` marked (`base`, or the
  `OWNER/REPO` a remote fetches; several marks, or one no remote answers to, choose
  nothing), else the `upstream` remote, else `origin`, else the first by name, never one
  that is a folder; the grouping key ignores the capitals the remote
  writes while the repository's name and owner keep them. The checkout's folder may begin
  or end in spaces, and beside it is another repository, in the folder of the name
  without them, which is never the one identified (hal-c2#3971). Pure over a scratch
  repo, so a plain `forall`. A project stored with another identity than its checkout has takes
  the checkout's on `HalC2.Projects.identify_repositories/0`, or on `identify_repository/1`
  for it alone, whichever field differed, also when the MC restarted in between, and a
  second pass writes nothing. So does one whose checkout was too slow to read as it was
  added.
  """

  use ExUnit.Case, async: false
  use PropCheck

  @moduletag timeout: :infinity

  @names ~w(origin upstream alpha zeta fork)
  @folders [
    "/srv/git/shop",
    "../shared",
    ".",
    "~/git/shop",
    "file:///srv/git/shop",
    "C:\\git\\shop"
  ]

  property "the chosen remote is gh's, else upstream, else origin, else the first by name, never a folder",
    numtests: HalC2.Prop.numtests(100),
    max_size: 12 do
    forall {folder, remotes, marks} <- {folder(), remotes(), marks()} do
      home = HalC2.Prop.scratch_home("project_repository")
      root = checkout(home, folder)

      for {name, url} <- remotes, do: git!(root, ["remote", "add", name, url])

      for {name, mark} <- marks, do: git!(root, ["config", "remote.#{name}.gh-resolved", mark])

      hosted = for {name, "https://" <> _ = url} <- remotes, do: {name, url}
      preferred = Enum.sort_by(hosted, fn {name, _} -> {rank(name), name} end)

      # The marks of remotes that can be fetched from.
      marked =
        case Enum.filter(marks, fn {name, _} -> List.keymember?(hosted, name, 0) end) do
          [{name, "base"}] ->
            name

          [{_name, mark}] ->
            url = String.downcase("https://github.com/#{mark}.git")
            Enum.find_value(preferred, fn {name, at} -> String.downcase(at) == url && name end)

          _ ->
            nil
        end

      expected = marked || with [{name, _} | _] <- preferred, do: name, else: ([] -> nil)

      identity = HalC2.Projects.repository_identity(root)

      if expected do
        {_, url} = List.keyfind(hosted, expected, 0)

        [owner, name] =
          url |> String.split("/") |> Enum.take(-2) |> Enum.map(&String.replace(&1, ".git", ""))

        identity["rootPath"] == root and
          identity["locator"]["remoteName"] == expected and
          identity["canonicalKey"] == String.downcase("github.com/#{owner}/#{name}") and
          {identity["owner"], identity["name"]} == {owner, name}
      else
        identity == nil
      end
    end
  end

  property "a stored identity converges to the checkout's and a second pass writes nothing",
    numtests: HalC2.Prop.numtests(30),
    max_size: 12 do
    forall {folder, remotes, slow, stale, first, restart, second} <-
             {folder(), hosted_remotes(), boolean(), stale(), pass(), boolean(), pass()} do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            home = HalC2.Prop.scratch_home("project_repository_identify")
            root = checkout(home, folder)
            for {name, url} <- remotes, do: git!(root, ["remote", "add", name, url])

            services = [
              {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
              HalC2.Settings,
              HalC2.Streams,
              HalC2.Shell
            ]

            HalC2.Prop.start_services(services)

            if slow, do: Application.put_env(:hal_c2, :repository_lookup_ms, 0)

            {:ok, %{"workspaceRoot" => stored_root} = created} =
              HalC2.Projects.mutate(%{
                "type" => "project.create",
                "projectId" => "p1",
                "workspaceRoot" => root
              })

            Application.delete_env(:hal_c2, :repository_lookup_ms)
            computed = HalC2.Projects.repository_identity(root)
            told = created["repositoryIdentity"] == if(slow, do: nil, else: computed)

            # A slow one is identified on its own; the stale identity is stored after that.
            for pid <- Task.Supervisor.children(HalC2.Streams.Tasks) do
              ref = Process.monitor(pid)
              receive do: ({:DOWN, ^ref, _, _, _} -> :ok)
            end

            told = told and stored("p1")["repositoryIdentity"] == computed
            :ok = store("p1", stale.(computed))
            HalC2.Streams.flush_shell("p1")
            :ok = identify(first)
            HalC2.Streams.flush_shell("p1")
            converged = stored("p1")["repositoryIdentity"]
            seq = seq("p1")

            if restart do
              HalC2.Prop.stop_services()
              HalC2.Prop.start_services(services)
            end

            :ok = identify(second)
            HalC2.Streams.flush_shell("p1")
            again = seq("p1")
            HalC2.Prop.stop_services()

            (told and stored_root == root and converged == computed and again == seq)
            |> when_fail(
              IO.inspect({told, stored_root, computed, converged, seq, again}, label: "identity")
            )
          end,
          fn ->
            %{
              folder: folder,
              slow: slow,
              stale: stale,
              remotes: remotes,
              first: first,
              restart: restart,
              second: second
            }
          end
        )
      end
    end
  end

  # The checkout's folder, and beside it the repository its name could be mistaken for.
  defp checkout(home, folder) do
    root = Path.join(home, folder)
    beside = Path.join(home, String.trim(folder))
    for dir <- Enum.uniq([root, beside]), do: File.mkdir_p!(dir)
    git!(root, ~w(init -q))

    if beside != root do
      git!(beside, ~w(init -q))
      git!(beside, ~w(remote add origin https://github.com/beside/neighbour.git))
    end

    root
  end

  defp folder, do: oneof(["checkout", "checkout ", " checkout", "  my checkout  "])

  # Every project, as the MC starts, or this one, as it is published.
  defp pass, do: oneof([:all, :one])

  defp identify(:all), do: HalC2.Projects.identify_repositories()
  defp identify(:one), do: HalC2.Projects.identify_repository("p1")

  # Ways a stored identity differs from the computed one, or does not.
  defp stale do
    oneof([
      fn identity -> identity end,
      fn identity -> put_in(identity, ["locator", "remoteName"], "elsewhere") end,
      fn identity ->
        Map.merge(identity, %{
          "displayName" => String.downcase(identity["displayName"]),
          "owner" => String.downcase(identity["owner"]),
          "name" => String.downcase(identity["name"])
        })
      end,
      fn identity -> Map.put(identity, "rootPath", "/gone") end,
      fn _identity -> %{"canonicalKey" => "github.com/old/key"} end
    ])
  end

  defp hosted_remotes do
    let remotes <- remotes() do
      hosted = for {_, "https://" <> _} = remote <- remotes, do: remote
      if hosted == [], do: [{"origin", "https://github.com/Acme/Shop.git"}], else: hosted
    end
  end

  defp store(id, identity) do
    HalC2.Streams.transact(id, :project, fn state ->
      current = HalC2.StreamState.get(state, "project")[id]
      next = Map.put(current, "repositoryIdentity", identity)
      {[{"project", id, HalC2.Patch.diff(current, next)}], :ok}
    end)
  end

  defp stored(id) do
    HalC2.StreamState.get(HalC2.StreamState.load(HalC2.Store.path(), id), "project")[id]
  end

  defp seq(id) do
    Enum.find_value(HalC2.Store.list_streams(HalC2.Store.path()), &(&1.id == id && &1.seq))
  end

  defp git!(cwd, args) do
    {_, 0} = System.cmd("git", args, cd: cwd, stderr_to_stdout: true)
  end

  defp rank(name), do: Enum.find_index(~w(upstream origin), &(&1 == name)) || 2

  # Mostly one mark, as gh leaves it.
  defp marks do
    let marks <-
          resize(
            2,
            list(
              {oneof(@names), oneof(["base", let({o, r} <- {part(), part()}, do: "#{o}/#{r}")])}
            )
          ) do
      Enum.uniq_by(marks, &elem(&1, 0))
    end
  end

  defp remotes do
    let names <- resize(5, list(oneof(@names))) do
      let urls <- vector(length(Enum.uniq(names)), url()) do
        Enum.zip(Enum.uniq(names), urls)
      end
    end
  end

  defp url do
    oneof([
      let({owner, repo} <- {part(), part()}, do: "https://github.com/#{owner}/#{repo}.git"),
      oneof(@folders)
    ])
  end

  defp part, do: oneof(~w(acme Acme shop Shop Zed))
end

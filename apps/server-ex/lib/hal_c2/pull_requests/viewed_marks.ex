defmodule HalC2.PullRequests.ViewedMarks do
  @moduledoc """
  The files a reader marked viewed, kept in this environment for a host that keeps none
  of its own (GitLab) or none its API tells of (Bitbucket): `pullRequests.filesViewed` and
  `pullRequests.setFilesViewed`.

  A mark is one `meta` row per file, keyed by provider, host, repository, number and
  reader, so the same repository on another install, or another account, has marks of
  its own. A host that does not say who is signed in has one reader, `""`. The row holds
  the version of the file the reader saw, at the commit their client says it showed or,
  when it names none, at the head there is when it is marked: a blob id, `""` for a file
  that commit does not have (one the change deletes), or `nil` when the host could not say
  what the head has.

  A mark reads as `viewed` while the head still has the file at that version, and as
  `dismissed` (changed since it was viewed) once it has another. A mark with no version,
  or a file the host gives no version for now, reads as viewed: a host that cannot answer
  costs the marks their staleness, not the marks. Unmarking deletes the row, and a batch
  of marks is written in one transaction, so all of it lands or none does. A merge
  request's marks go once a listing, a preview or its detail shows it closed or merged.

  The versions GitLab named are remembered for the commit last asked about, as no commit
  changes them, so a run of marks does not ask for them again: of the 1000 files asked
  about most recently, in `HalC2.PullRequests.Reads`, which forgets them with the head
  they were read at. Bitbucket's are read with the pull request's whole patch
  (`HalC2.PullRequests.Bitbucket.versions/4`), so all of them are remembered at once.
  """

  alias HalC2.PullRequests.{Bitbucket, Hosts, Identities, Reads, SeenCommit}
  alias HalC2.SourceControl.Cli
  alias HalC2.Store
  require Logger

  @max_marks 500
  @max_versions 1000
  # How long remembered versions go unasked before they are read again.
  @versions_ttl 600_000
  @paths_per_request 100
  @timeout 30_000
  @unreachable "This environment could not reach its record of which files you have seen."

  @doc "Whether marks on a host of kind `kind` are kept here."
  def keeps?(kind), do: kind in ["gitlab", "bitbucket"]

  @doc """
  The reader's marks in `project`'s change request `number` (`PullRequestFilesViewedResult`).
  `memory` is `{key, now}`, the `HalC2.PullRequests.Reads` key its files' versions are
  remembered under and the time there; with a nil key nothing is remembered.
  """
  def files_viewed(project, number, memory \\ {nil, 0}) do
    with {:ok, viewer} <- viewer(project),
         {:ok, marks} <- marks(prefix(project, number, viewer)) do
      shown = marks |> Enum.sort() |> Enum.take(@max_marks)

      revisions =
        case revisions(project, number, Enum.map(shown, &elem(&1, 0)), nil, memory) do
          {:ok, revisions} ->
            revisions

          {:error, reason} ->
            Logger.warning(
              "reporting viewed files without the head's versions: #{inspect(reason)}"
            )

            %{}
        end

      files =
        for {path, revision} <- shown do
          head = Map.get(revisions, path)
          changed? = revision != nil and head != nil and head != revision
          %{"path" => path, "state" => if(changed?, do: "dismissed", else: "viewed")}
        end

      {:ok, %{"files" => files, "truncated" => map_size(marks) > @max_marks}}
    end
  end

  @doc """
  Marks each of `files` (`%{"path", "viewed"}`) viewed at the version the commit `seen` has
  of it, or without one the head has now, or forgets its mark. `:ok`, or `{:error, {reason,
  detail}}`. A file the host gives no version for at `seen` is not marked, as nothing would
  ever show it changed; the rest of the batch is. `memory` is `files_viewed/3`'s.
  """
  def set_files_viewed(project, number, files, seen \\ nil, memory \\ {nil, 0}) do
    with {:ok, viewer} <- viewer(project) do
      cleared = for %{"viewed" => true, "path" => path} <- files, do: path

      {revisions, unread} =
        case revisions(project, number, cleared, seen, memory) do
          {:ok, revisions} ->
            {revisions, nil}

          {:error, reason} ->
            Logger.warning("marking files viewed without their versions: #{inspect(reason)}")
            {%{}, reason}
        end

      prefix = prefix(project, number, viewer)
      unmarked = if seen, do: Enum.reject(cleared, &is_map_key(revisions, &1)), else: []

      changes =
        for %{"path" => path} = file <- files,
            file["viewed"] != true or path not in unmarked do
          # A path the host left out is stored with no version rather than `""`, which is
          # itself an answer: the file deleted.
          {prefix <> path, if(file["viewed"] == true, do: JSON.encode!(revisions[path]))}
        end

      with :ok <- store(fn -> Store.change_metas(changes) end) do
        cond do
          unmarked == [] ->
            :ok

          unread != nil ->
            {:error, unread}

          true ->
            {:error,
             {:failed,
              "#{host_name(project)} did not say what that commit has, so #{SeenCommit.unmarked(unmarked)}."}}
        end
      end
    end
  end

  @doc """
  Forgets every reader's marks in those of `items` (change requests of `project`, as a
  listing, a preview or a detail gives them) that closed or merged: nobody reviews them
  again. A record that cannot be reached keeps them for the next read that sees them.
  """
  def forget_finished(project, items) do
    finished =
      for %{"state" => state, "number" => n} <- items,
          state in ~w(closed merged),
          into: MapSet.new(),
          do: n

    if MapSet.size(finished) > 0 do
      # Every key in the project's repository starts so, its number next.
      repository = repository_prefix(project)
      skip = byte_size(repository)

      store(fn ->
        forgotten =
          for {key, _} <- Store.metas(Store.path(), repository),
              {n, "," <> _} <- [Integer.parse(binary_part(key, skip, byte_size(key) - skip))],
              n in finished,
              do: {key, nil}

        if forgotten == [], do: :ok, else: Store.change_metas(forgotten)
      end)
    end

    :ok
  end

  # The key prefix of one reader's marks in one change request. JSON closes its own
  # array, so no other scope's prefix starts another's key.
  defp prefix(project, number, viewer),
    do:
      "pullRequests.viewed " <>
        JSON.encode!([project.kind, project.host, project.repository, number, viewer])

  # The key prefix of every mark in the project's repository: the scope's array up to its
  # change request number.
  defp repository_prefix(project) do
    scope = JSON.encode!([project.kind, project.host, project.repository])
    "pullRequests.viewed " <> binary_part(scope, 0, byte_size(scope) - 1) <> ","
  end

  defp marks(prefix) do
    store(fn ->
      {:ok,
       for {key, value} <- Store.metas(Store.path(), prefix), into: %{} do
         {binary_part(key, byte_size(prefix), byte_size(key) - byte_size(prefix)),
          JSON.decode!(value)}
       end}
    end)
  end

  defp store(fun) do
    case fun.() do
      {:error, reason} -> unreachable(reason)
      result -> result
    end
  rescue
    error -> unreachable(error)
  catch
    :exit, reason -> unreachable(reason)
  end

  defp unreachable(reason) do
    Logger.warning("the record of viewed files could not be reached: #{inspect(reason)}")
    {:error, {:failed, @unreachable}}
  end

  defp host_name(%{kind: "bitbucket"}), do: "Bitbucket"
  defp host_name(_project), do: "GitLab"

  # The signed-in account, or `""` when the host does not name one, believed for
  # as long as `HalC2.PullRequests.Identities` holds it.
  defp viewer(project) do
    credential =
      case project do
        %{account: account} -> account && elem(account, 0)
        %{kind: "bitbucket"} -> HalC2.SourceControl.bitbucket_credential(project.host)
        _ -> Hosts.credential(project)
      end

    Identities.believed(project.kind, project.host, credential, fn -> account(project) end)
  end

  defp account(%{kind: "bitbucket"} = project), do: Bitbucket.account(project)

  defp account(project) do
    case glab(project, ["api", "user"]) do
      {:ok, %{"username" => login}} when is_binary(login) and login != "" -> {:ok, login}
      {:ok, _} -> {:ok, ""}
      error -> error
    end
  end

  # The version the commit `seen`, or without one the change request's head, has of each of
  # `paths`, as blob ids, `""` for a path it does not have. A batch GitLab did not answer
  # leaves its paths out: it says nothing about them, and reading them as deleted would flag
  # every mark as changed. A commit GitLab does not have is answered like one without the
  # files, so marks made at it read as changed while the head has them.
  defp revisions(_project, _number, [], _seen, _memory), do: {:ok, %{}}

  # A file the patch leaves out is one the pull request no longer changes. At another commit
  # than the head's, which is all there is a patch of, nothing is known of any.
  defp revisions(%{kind: "bitbucket"} = project, number, paths, seen, {key, now}) do
    token = Reads.token()

    known =
      case key && Reads.last_good(key, now, @versions_ttl) do
        {:ok, known, _at} -> known
        nil -> nil
      end

    with {:ok, {commit, versions} = read} <- Bitbucket.versions(project, number, seen, known) do
      if key && read != known, do: Reads.put(key, now, read, token)

      if seen == nil or String.starts_with?(seen, String.downcase(commit)),
        do: {:ok, Map.new(paths, &{&1, Map.get(versions, &1, "")})},
        else: {:ok, %{}}
    end
  end

  defp revisions(project, number, paths, seen, memory) do
    token = Reads.token()

    with {:ok, commit} <- if(seen, do: {:ok, seen}, else: head(project, number)),
         remembered = remembered(memory, commit),
         known = remembered |> Map.new() |> Map.take(paths),
         {:ok, read} <- read_revisions(project, commit, paths -- Map.keys(known)) do
      revisions = Map.merge(known, read)
      remember(memory, commit, paths, revisions, remembered, token)
      {:ok, revisions}
    end
  end

  defp read_revisions(project, commit, paths) do
    paths
    |> Enum.chunk_every(@paths_per_request)
    |> Enum.reduce_while({:ok, %{}}, fn batch, {:ok, acc} ->
      case blobs(project, commit, batch) do
        {:ok, nil} ->
          {:cont, {:ok, acc}}

        {:ok, found} ->
          {:cont, {:ok, Enum.reduce(batch, acc, &Map.put(&2, &1, Map.get(found, &1, "")))}}

        error ->
          {:halt, error}
      end
    end)
  end

  # `[{path, blob id}]` at `commit`, the file asked about last first.
  defp remembered({nil, _now}, _commit), do: []

  defp remembered({key, now}, commit) do
    case Reads.last_good(key, now, @versions_ttl) do
      {:ok, {^commit, versions}, _at} -> versions
      _ -> []
    end
  end

  # Only a version is kept. A file the commit was said not to have (`""`) is asked about each
  # time, as GitLab says the same of a commit it does not have yet, and so is one GitLab did
  # not answer about, which `revisions` leaves out.
  defp remember({nil, _now}, _commit, _paths, _revisions, _before, _token), do: :ok

  defp remember({key, now}, commit, paths, revisions, before, token) do
    asked =
      for path <- Enum.reverse(paths),
          oid = Map.get(revisions, path, ""),
          oid != "",
          do: {path, oid}

    versions = (asked ++ before) |> Enum.uniq_by(&elem(&1, 0)) |> Enum.take(@max_versions)
    Reads.put(key, now, {commit, versions}, token)
  end

  # The head the change request's diff is drawn from, not wherever its branch is now.
  defp head(project, number) do
    path =
      "projects/#{URI.encode(project.repository, &URI.char_unreserved?/1)}/merge_requests/#{number}"

    case glab(project, ["api", path]) do
      {:ok, %{"diff_refs" => %{"head_sha" => sha}}} when is_binary(sha) and sha != "" ->
        {:ok, sha}

      {:ok, _} ->
        {:error, {:failed, "GitLab gave no head for merge request #{number}."}}

      error ->
        error
    end
  end

  # Blob ids by path at `ref`, or nil when GitLab did not answer for the project at all.
  defp blobs(project, ref, paths) do
    query =
      "query { project(fullPath: #{JSON.encode!(project.repository)}) { repository { " <>
        "blobs(ref: #{JSON.encode!(ref)}, paths: #{JSON.encode!(paths)}) { nodes { path oid } } } } }"

    case glab(project, ["api", "graphql", "-f", "query=" <> query]) do
      {:ok, %{"data" => %{"project" => %{"repository" => %{"blobs" => %{"nodes" => nodes}}}}}}
      when is_list(nodes) ->
        {:ok,
         for(
           %{"path" => path, "oid" => oid} <- nodes,
           is_binary(path) and is_binary(oid),
           into: %{},
           do: {path, oid}
         )}

      {:ok, %{"data" => _}} ->
        {:ok, nil}

      {:ok, _} ->
        {:error, {:failed, "GitLab did not say which versions the merge request's files are at."}}

      error ->
        error
    end
  end

  defp glab(project, args) do
    with {:ok, out, _} <-
           Cli.run("glab", args, cd: project.root, host: project.host, timeout: @timeout) do
      case out |> String.trim() |> JSON.decode() do
        {:ok, decoded} -> {:ok, decoded}
        _ -> {:ok, nil}
      end
    end
  end
end

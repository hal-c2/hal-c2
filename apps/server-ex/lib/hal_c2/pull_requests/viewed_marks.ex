defmodule HalC2.PullRequests.ViewedMarks do
  @moduledoc """
  The files a reader marked viewed, kept in this environment for a host that keeps none
  of its own (GitLab): `pullRequests.filesViewed` and `pullRequests.setFilesViewed`.

  A mark is one `meta` row per file, keyed by provider, host, repository, number and
  reader, so the same repository on another install, or another account, has marks of
  its own. A host that does not say who is signed in has one reader, `""`. The row holds
  the version the head had of the file when it was marked: a blob id, `""` for a file the
  head does not have (one the change deletes), or `nil` when the host could not say.

  A mark reads as `viewed` while the head still has the file at that version, and as
  `dismissed` (changed since it was viewed) once it has another. A mark with no version,
  or a file the host gives no version for now, reads as viewed: a host that cannot answer
  costs the marks their staleness, not the marks. Unmarking deletes the row, and a batch
  of marks is written in one transaction, so all of it lands or none does. A merge
  request's marks go once a listing or a preview shows it closed or merged.
  """

  alias HalC2.PullRequests.Identities
  alias HalC2.SourceControl.Cli
  alias HalC2.Store
  require Logger

  @max_marks 500
  @paths_per_request 100
  @timeout 30_000
  @unreachable "This environment could not reach its record of which files you have seen."

  @doc "The reader's marks in `project`'s change request `number` (`PullRequestFilesViewedResult`)."
  def files_viewed(project, number) do
    with {:ok, viewer} <- viewer(project),
         {:ok, marks} <- marks(prefix(project, number, viewer)) do
      shown = marks |> Enum.sort() |> Enum.take(@max_marks)

      revisions =
        case revisions(project, number, Enum.map(shown, &elem(&1, 0))) do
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
  Marks each of `files` (`%{"path", "viewed"}`) viewed at the version the head has of it
  now, or forgets its mark. `:ok`, or `{:error, {reason, detail}}`.
  """
  def set_files_viewed(project, number, files) do
    with {:ok, viewer} <- viewer(project) do
      cleared = for %{"viewed" => true, "path" => path} <- files, do: path

      revisions =
        case cleared != [] && revisions(project, number, cleared) do
          {:ok, revisions} ->
            revisions

          {:error, reason} ->
            Logger.warning("marking files viewed without the head's versions: #{inspect(reason)}")
            %{}

          false ->
            %{}
        end

      prefix = prefix(project, number, viewer)

      changes =
        for %{"path" => path} = file <- files do
          # A path the host left out is stored with no version rather than `""`, which is
          # itself an answer: the file deleted.
          {prefix <> path, if(file["viewed"] == true, do: JSON.encode!(revisions[path]))}
        end

      store(fn -> Store.change_metas(changes) end)
    end
  end

  @doc """
  Forgets every reader's marks in those of `items` (change requests of `project`, as a
  listing or a preview gives them) that closed or merged: nobody reviews them again.
  A record that cannot be reached keeps them for the next read that sees them.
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

  # The signed-in GitLab account, or `""` when the host does not name one, believed for
  # as long as `HalC2.PullRequests.Identities` holds it.
  defp viewer(project) do
    Identities.believed("gitlab", project.host, credential(project), fn ->
      case glab(project, ["api", "user"]) do
        {:ok, %{"username" => login}} when is_binary(login) and login != "" -> {:ok, login}
        {:ok, _} -> {:ok, ""}
        error -> error
      end
    end)
  end

  # A fingerprint of the token `glab` holds for the project's host, nil when it holds none.
  defp credential(project) do
    case Cli.run("glab", ["config", "get", "token", "--host", project.host],
           cd: project.root,
           timeout: @timeout
         ) do
      {:ok, out, _} ->
        case String.trim(out) do
          "" -> nil
          token -> :crypto.hash(:sha256, token) |> Base.encode16(case: :lower)
        end

      _ ->
        nil
    end
  end

  # The version the change request's head has of each of `paths`, as blob ids, `""` for a
  # path the head does not have. A batch GitLab did not answer leaves its paths out: it
  # says nothing about them, and reading them as deleted would flag every mark as changed.
  defp revisions(_project, _number, []), do: {:ok, %{}}

  defp revisions(project, number, paths) do
    with {:ok, head} <- head(project, number) do
      paths
      |> Enum.chunk_every(@paths_per_request)
      |> Enum.reduce_while({:ok, %{}}, fn batch, {:ok, acc} ->
        case blobs(project, head, batch) do
          {:ok, nil} ->
            {:cont, {:ok, acc}}

          {:ok, found} ->
            {:cont, {:ok, Enum.reduce(batch, acc, &Map.put(&2, &1, Map.get(found, &1, "")))}}

          error ->
            {:halt, error}
        end
      end)
    end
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
    with {:ok, out, _} <- Cli.run("glab", args, cd: project.root, timeout: @timeout) do
      case out |> String.trim() |> JSON.decode() do
        {:ok, decoded} -> {:ok, decoded}
        _ -> {:ok, nil}
      end
    end
  end
end

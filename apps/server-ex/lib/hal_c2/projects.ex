defmodule HalC2.Projects do
  @moduledoc """
  Projects on this MC (`projects.mutate`) and the folder browser used to pick a
  project's workspace root (`filesystem.browse`).

  A project is its own stream holding one `project` entity in the shape of the
  contracts' `Project`; its sidebar row follows from it (`HalC2.Projection`).
  New projects start untrusted, deferring repository-supplied commands until the
  user trusts them. Records without the flag predate trust and stay trusted.
  Deleting sets `deletedAt`, which removes it from clients' sidebars.

  A project the user pinned has `pinnedAt`, an archived one `archivedAt`, both set and
  cleared by `project.update` (`pinned`, `archived`). They only tell clients where to
  list it: its threads, settings, files and schedules go on. Adding an archived
  project's folder again unarchives it.

  A project in a git checkout carries the contracts' `RepositoryIdentity`, keyed by
  its origin. Clients group projects on different machines by its `canonicalKey`,
  which is how a new thread's composer offers every machine with a checkout.
  """

  alias HalC2.{Patch, StreamState}
  alias HalC2.Orchestration.Entities

  # `existing_script_ids` is an import's saved script ids, already saved under
  # whatever rules then held: a create carrying them keeps them. It is an
  # option, not a field of `m`, so no client can name its own ids existing.
  # `imported` marks a project the user already had, whose folder is kept as it is.
  @spec mutate(map, keyword) :: {:ok, map} | {:error, String.t()}
  def mutate(m, opts \\ []) do
    case apply_mutation(m, opts) do
      {:error, {:owned, message, _owner}} -> {:error, message}
      reply -> reply
    end
  end

  @doc """
  `mutate/1` for a client: a folder another project owns is refused with that
  project's id in `projectId`, so the client can open the project it was after.
  """
  @spec mutate_for_client(map) :: {:ok, map} | {:error, String.t() | map}
  def mutate_for_client(m) do
    case apply_mutation(m, []) do
      {:error, {:owned, message, owner}} ->
        {:error, %{"_tag" => "WorkspaceInUse", "message" => message, "projectId" => owner}}

      reply ->
        reply
    end
  end

  @doc """
  Readies project `id` for a clone into its folder `root`: what it holds is about to
  change, so trust given to it is asked for again. `:in_use` when it has threads (as an
  unforced `project.delete` sees them), an error when it is no longer at `root`; the
  project is then left as it is.
  """
  @spec take_for_clone(String.t(), String.t()) :: :ok | :in_use | {:error, String.t()}
  def take_for_clone(id, root) do
    if threads(id) == [] do
      taken =
        update(id, fn
          %{"workspaceRoot" => ^root, "trusted" => false} = current ->
            current

          %{"workspaceRoot" => ^root} = current ->
            Map.merge(current, %{"trusted" => false, "updatedAt" => Entities.now()})

          _moved ->
            {:error, "Project #{id} has just moved to another folder. Clone again."}
        end)

      with {:ok, _} <- taken, do: :ok
    else
      :in_use
    end
  end

  defp apply_mutation(%{"type" => "project.create", "projectId" => id} = m, opts) do
    # An import names a folder it read, not one a user typed.
    given = m["workspaceRoot"] || ""
    root = if opts[:imported], do: workspace_root(given), else: typed_folder(given)

    cond do
      root == "" ->
        {:error, "a workspace folder is required"}

      relative?(root) ->
        {:error, relative_error(root)}

      nameless?(root) ->
        {:error, nameless_error()}

      HalC2.Workspace.mc_own_dir?(root) ->
        {:error, "#{root} is inside the MC's own directories"}

      refusal = shape_refusal(m, Keyword.get(opts, :existing_script_ids, [])) ->
        {:error, refusal}

      not File.dir?(root) and m["createWorkspaceRootIfMissing"] != true ->
        {:error, "#{root} does not exist on this machine"}

      owner = owner(root, id) ->
        if opts[:imported] != true, do: update(owner, &organize(&1, %{"archived" => false}))
        {:error, {:owned, "Workspace #{root} already belongs to project #{owner}.", owner}}

      opts[:imported] != true and worktree_container?(root) ->
        {:error, container_error(root)}

      true ->
        make_missing_dirs!(root)
        at = Entities.now()

        project = %{
          "id" => id,
          "title" => m["title"] || String.trim(Path.basename(root)),
          "workspaceRoot" => root,
          "defaultModelSelection" => m["defaultModelSelection"],
          "trusted" => Keyword.get(opts, :trusted, false),
          "scripts" => HalC2.ProjectScripts.one_on_settle(m["scripts"] || [], []),
          "createdAt" => at,
          "updatedAt" => at,
          "deletedAt" => nil
        }

        found = look_up(root)
        identity = with :later <- found, do: nil, else: ({:ok, identity} -> identity)
        project = identify(identity).(project)

        {:ok, _} = HalC2.Streams.commit(id, :project, [{"project", id, Patch.diff(nil, project)}])
        if found == :later, do: identify_later(id)
        {:ok, contract(project)}
    end
  end

  defp apply_mutation(%{"type" => "project.update", "projectId" => id} = m, _opts) do
    fields =
      m
      |> Map.take(
        ~w(title defaultModelSelection trusted scripts autoPull projectIcon faviconPath defaultThreadEnvMode)
      )
      |> then(
        &if(m["workspaceRoot"],
          do: Map.put(&1, "workspaceRoot", updated_root(id, m["workspaceRoot"])),
          else: &1
        )
      )

    # Only a scripts update needs the saved ids, and only this project's.
    existing =
      if Map.has_key?(fields, "scripts") do
        path = HalC2.Store.path()
        project = StreamState.get(StreamState.load(path, id), "project")[id]

        if project && project["deletedAt"] == nil,
          do: for(script <- List.wrap(project["scripts"]), is_map(script), do: script["id"]),
          else: []
      else
        []
      end

    refused =
      case relative_root(fields) do
        {:refused, error} -> {:refused, error}
        nil -> if(error = shape_refusal(fields, existing), do: {:refused, error})
      end

    root = fields["workspaceRoot"]

    case refused || (root && (owner(root, id) || moved_to_container(root, id))) do
      {:refused, error} ->
        {:error, error}

      nil ->
        # A moved project belongs to the repository of its new folder, if any.
        found = if root, do: look_up(root)

        identify =
          case found do
            nil -> fn next, _current -> next end
            {:ok, identity} -> fn next, _current -> identify(identity).(next) end
            # Named its own folder again, it keeps what it had.
            :later -> &if(&2["workspaceRoot"] == root, do: &1, else: identify(nil).(&1))
          end

        # An update that changes nothing keeps the update time, so nothing is recorded.
        updated =
          update(id, fn current ->
            next = current |> Map.merge(fields) |> one_on_settle(current) |> identify.(current)

            next =
              if next == current, do: current, else: Map.put(next, "updatedAt", Entities.now())

            organize(next, m)
          end)

        if found == :later, do: identify_later(id)
        updated

      owner ->
        {:error,
         {:owned, "Workspace #{fields["workspaceRoot"]} already belongs to project #{owner}.",
          owner}}
    end
  end

  # A project with threads is deleted only with `force`, which deletes its threads first.
  defp apply_mutation(%{"type" => "project.delete", "projectId" => id} = m, _opts) do
    case {threads(id), m["force"] == true} do
      {[_ | _], false} ->
        {:error, "Project #{id} is not empty."}

      {threads, _} ->
        with :ok <- delete_threads(threads, m["commandId"] || "project.delete:#{id}"),
             :ok <- HalC2.ProjectClones.discard(id) do
          deleted =
            update(
              id,
              &Map.merge(&1, %{"deletedAt" => Entities.now(), "updatedAt" => Entities.now()})
            )

          # A delete that stopped after tombstoning left the overrides behind, and a
          # repeated delete is refused by `update/2`: drop the leftover then too, so
          # the refusal is not what keeps it there for good.
          case deleted do
            {:ok, _} -> drop_overrides(id)
            {:error, _} -> if deleted?(id), do: drop_overrides(id)
          end

          deleted
        end
    end
  end

  defp apply_mutation(%{"type" => type}, _opts), do: {:error, "#{type} is not supported"}

  # Whether the stored project is tombstoned: `update/2` refuses it and one that
  # never existed with the same "unknown project", and only the tombstoned one's
  # leftover overrides are a deleted project's to drop.
  defp deleted?(id) do
    path = HalC2.Store.path()
    project = StreamState.get(StreamState.load(path, id), "project")[id]
    match?(%{"deletedAt" => at} when is_binary(at), project)
  end

  # A deleted project's settings go with it: a provider it turned on would otherwise
  # stay checked for a project nobody can open (upstream #17879). Its worktree
  # cleanup rule stays, for the worktrees it leaves behind (upstream #36649).
  defp drop_overrides(id), do: retire_overrides([id])

  defp retire_overrides(ids) do
    overrides = HalC2.Settings.settings()["projectSettingsOverrides"] || %{}

    if without_overrides(overrides, ids) != overrides do
      HalC2.Settings.update(fn settings ->
        Map.update(settings, "projectSettingsOverrides", %{}, &without_overrides(&1 || %{}, ids))
      end)
    end
  end

  defp without_overrides(overrides, ids) do
    Enum.reduce(ids, overrides, fn id, acc ->
      case acc[id] do
        %{"worktreeCleanup" => %{} = rule} -> Map.put(acc, id, %{"worktreeCleanup" => rule})
        _ -> Map.delete(acc, id)
      end
    end)
  end

  @doc """
  Drops the settings overrides of every project that is deleted, but for its
  worktree cleanup rule. A project removed with the MC stopped
  (`HalC2.ProjectCommand`, or any other offline route) has no Settings to drop its
  overrides, so the MC does it as it starts. Overrides of ids that are not
  projects here are kept.
  """
  def drop_deleted_overrides do
    ids = Map.keys(HalC2.Settings.settings()["projectSettingsOverrides"] || %{})
    retire_overrides(Enum.filter(ids, &deleted?/1))
    :ok
  end

  # `fun` answers the project as it is to be, or an error that leaves it as it is.
  defp update(id, fun) do
    HalC2.Streams.transact(id, :project, fn state ->
      case StreamState.get(state, "project")[id] do
        nil ->
          {[], {:error, "unknown project #{id}"}}

        # A deleted project is as good as gone: it cannot be updated or deleted again.
        %{"deletedAt" => at} when is_binary(at) ->
          {[], {:error, "unknown project #{id}"}}

        current ->
          case fun.(current) do
            {:error, _} = error -> {[], error}
            next -> changed(id, Patch.diff(current, next), next)
          end
      end
    end)
  end

  # Pins, archives and their opposites asked for in `m`; anything but true or false leaves
  # them as they are. One repeated keeps when it was first asked for.
  defp organize(project, m) do
    Enum.reduce(
      [{"pinned", "pinnedAt"}, {"archived", "archivedAt"}],
      project,
      fn {asked, field}, project ->
        case m[asked] do
          true -> Map.put(project, field, project[field] || Entities.now())
          false -> Map.delete(project, field)
          _ -> project
        end
      end
    )
  end

  defp changed(_id, :unchanged, project), do: {[], {:ok, contract(project)}}
  defp changed(id, patch, project), do: {[{"project", id, patch}], {:ok, contract(project)}}

  defp identify(nil), do: &Map.delete(&1, "repositoryIdentity")
  defp identify(identity), do: &Map.put(&1, "repositoryIdentity", identity)

  @doc """
  Whether repository-supplied commands may run for a project: `true`, `false`, or
  `:unknown` when the store cannot be read (stopped, or a file that fails to open,
  which raises rather than exits). Records written before workspace trust have no
  flag and stay trusted; only an explicit `false` defers them. An id naming no
  project is untrusted. A record passed in whose id is not stored yet goes by its
  own flag, and no project at all (`nil`) has no repository configuration to defer.
  """
  def trust(%{} = project) do
    case is_binary(project["id"]) and stored_project(project["id"]) do
      %{} = latest -> flag(latest)
      _ -> flag(project)
    end
  catch
    _kind, _ -> :unknown
  end

  def trust(id) when is_binary(id) do
    case stored_project(id) do
      %{} = project -> flag(project)
      _ -> false
    end
  catch
    _kind, _ -> :unknown
  end

  def trust(nil), do: true

  @doc """
  Whether repository-supplied commands may run for a project, for anything that
  starts now: a provider launch, a setup script, a one-shot generation. Fails closed:
  a `trust/1` that cannot be read is untrusted.
  """
  def trusted?(project), do: trust(project) == true

  @doc """
  The trust a live session, launched under `launched`, runs its next turn under: the
  project's, or `launched` when it cannot be read (#1965). Fail closed there and a
  store that is briefly unreadable starts a trusted session again without its
  repository configuration, then again with it once the store is back. A session
  that starts anew asks `trusted?/1`; `launched` of nil, no live session, is untrusted.
  """
  def trusted?(project, launched) do
    case trust(project) do
      :unknown -> launched == true
      trusted -> trusted
    end
  end

  defp flag(project), do: Map.get(project, "trusted", true) != false

  defp stored_project(id) do
    HalC2.StreamState.get(HalC2.StreamState.load(HalC2.Store.path(trust_store()), id), "project")[
      id
    ]
  end

  # The store trust is read from. Tests name one that is not running to stand for a
  # store that cannot be read.
  defp trust_store, do: Application.get_env(:hal_c2, :trust_store, HalC2.Store)

  # `repository_identity/1` for a project being added or moved, which does not wait for a
  # checkout that is slow to read: `:later` (`identify_later/1`) once one git command took
  # longer than `:repository_lookup_ms`.
  defp look_up(root) do
    ms = Application.get_env(:hal_c2, :repository_lookup_ms, 2_000)

    case HalC2.Git.bounded(ms, fn -> repository_identity(root) end) do
      {:ok, identity} -> {:ok, identity}
      {:error, _slow} -> :later
    end
  end

  defp identify_later(id), do: HalC2.Streams.Tasks.start(fn -> identify_repository(id) end)

  @doc """
  The repository a checkout belongs to, as the contracts' `RepositoryIdentity`: that of the
  remote `gh repo set-default` marked, else its most telling remote (`upstream`, else
  `origin`, else the first by name), normalized
  as `HalC2.AgentSessions.remote_key/1` does. A remote that is a folder names no
  repository and is skipped. A bare repository's root is its git dir. Nil outside a
  repository or without a hosted remote.
  """
  def repository_identity(root) do
    with true <- is_binary(root) and File.dir?(root),
         git = git_opts(root),
         {:ok, {name, remote}} <- primary_remote(root, git),
         {:ok, top} <- repository_root(root, git) do
      url = without_credentials(remote)
      key = HalC2.AgentSessions.remote_key(url)
      # `host/owner/.../name` without the host, in the capitals the remote writes
      # (the key is lowercase, so grouping ignores them).
      path =
        case HalC2.RepositoryKey.parts(url) do
          {_host, path} -> path
          nil -> display_path(url, key)
        end

      segments = String.split(path, "/", trim: true)

      %{
        "canonicalKey" => key,
        "locator" => %{
          "source" => "git-remote",
          "remoteName" => name,
          "remoteUrl" => url
        },
        "rootPath" => top,
        "displayName" => path,
        "owner" => List.first(segments),
        "name" => List.last(segments)
      }
      |> Map.reject(fn {_field, value} -> value in [nil, ""] end)
    else
      _ -> nil
    end
  end

  # A folder that is itself a bare repository is named to git (`GIT_DIR`), as `HalC2.Git`
  # opens no other bare repository.
  defp git_opts(root) do
    if File.regular?(Path.join(root, "HEAD")) and File.dir?(Path.join(root, "objects")) and
         not File.exists?(Path.join(root, ".git")),
       do: [env: [{"GIT_DIR", root}]],
       else: []
  end

  defp repository_root(root, git) do
    case HalC2.Git.ok(root, ~w(rev-parse --show-toplevel), git) do
      {:ok, top} -> {:ok, HalC2.Git.path(top)}
      # A bare repository has no work tree to be the top of.
      _ when git != [] -> {:ok, root}
      error -> error
    end
  end

  @remote_settings "^remote\\..*\\.(url|gh-resolved)$"

  defp primary_remote(root, git) do
    with {:ok, out} <-
           HalC2.Git.ok(root, ["config", "--get-regexp", @remote_settings], git) do
      settings =
        for line <- String.split(out, "\n", trim: true),
            [_, name, field, value] <-
              [Regex.run(~r/^remote\.(.+?)\.(url|gh-resolved)\s+(.+)$/, String.trim(line))],
            do: {name, field, String.trim(value)}

      remotes = for {name, "url", url} <- settings, not folder?(url), into: %{}, do: {name, url}
      names = Enum.sort_by(Map.keys(remotes), &{&1 != "upstream", &1 != "origin", &1})
      marks = for {name, "gh-resolved", mark} <- settings, remotes[name], do: {name, mark}

      if name = marked_remote(marks, names, remotes) || List.first(names),
        do: {:ok, {name, remotes[name]}},
        else: :none
    end
  end

  # The remote of the repository `gh repo set-default` chose. It marks one remote with `base`,
  # for that remote's own repository, or with the `OWNER/REPO` of another on its host, which
  # counts when a remote fetches it. Several marks choose nothing.
  defp marked_remote([{name, "base"}], _names, _remotes), do: name

  defp marked_remote([{name, mark}], names, remotes) do
    key = &HalC2.AgentSessions.remote_key(without_credentials(remotes[&1]))
    [host | _] = String.split(key.(name), "/")
    Enum.find(names, &(key.(&1) == "#{host}/#{String.downcase(mark)}"))
  end

  defp marked_remote(_marks, _names, _remotes), do: nil

  # A remote that is a path, not a host to reach.
  defp folder?(url) do
    String.starts_with?(url, [".", "/", "~", "\\", "file:"]) or
      Regex.match?(~r/^[a-zA-Z]:[\\\/]/, url)
  end

  defp display_path(url, key) do
    lower = key |> String.split("/") |> Enum.drop(1) |> Enum.join("/")

    # The tail of the URL that spells the same path in its own capitals.
    stripped =
      url |> String.trim() |> String.replace(~r{/+$}, "") |> String.replace(~r/\.git$/i, "")

    case String.length(lower) do
      n when n > 0 ->
        tail = String.slice(stripped, -n, n)
        if String.downcase(tail) == lower, do: tail, else: lower

      _ ->
        lower
    end
  end

  # Clients see the remote, so a token embedded in an HTTPS origin stays behind.
  # An http(s) remote without the credentials, query or fragment a pasted clone
  # address can carry a token in (hal-c2#3112); the checkout keeps it to fetch.
  defp without_credentials(url) do
    case URI.parse(url) do
      %URI{scheme: scheme} = uri
      when scheme in ["http", "https"] and
             (is_binary(uri.userinfo) or is_binary(uri.query) or is_binary(uri.fragment)) ->
        URI.to_string(%{uri | userinfo: nil, query: nil, fragment: nil})

      _ ->
        url
    end
  end

  @doc """
  Gives this MC's projects the repository identity of their checkout when the
  shell starts or loads new code (`HalC2.Shell`): projects added before the MC
  recorded one, ones imported from an earlier install, and checkouts whose remote changed.
  Any field that differs is stored again (capitals, the remote's name), so projects stored
  before a correction take it once; an identity that is already right is not written. A
  folder that is gone, has no remote or is not read in time keeps what it had. Not a user
  edit, so the update time stays.
  """
  def identify_repositories do
    for {{_mc, id}, {"project", project}} <- HalC2.Shell.query(mc: :local, kind: "project"),
        do: identify_checkout(id, project)

    :ok
  end

  @doc """
  `identify_repositories/0` for one project, whose checkout may just have got its remote:
  a clone of it finished (`HalC2.ProjectClones`), it was published
  (`HalC2.SourceControl.Publish`), or a turn in it ended. It is grouped with its other
  checkouts, and offered on other machines, without waiting for a restart.
  """
  @spec identify_repository(String.t()) :: :ok
  def identify_repository(id), do: identify_checkout(id, saved(id))

  defp identify_checkout(id, %{} = project) do
    root = project["workspaceRoot"]

    # A git that never answers would keep every project after this one waiting.
    identity =
      with nil <- project["deletedAt"],
           {:ok, identity} <- HalC2.Git.bounded(30_000, fn -> repository_identity(root) end),
           do: identity,
           else: (_ -> nil)

    if identity != nil and identity != project["repositoryIdentity"] do
      # git was asked about `root`: a project moved meanwhile has its new folder's.
      update(id, fn
        %{"workspaceRoot" => ^root} = current -> identify(identity).(current)
        moved -> moved
      end)
    end

    :ok
  end

  defp identify_checkout(_id, nil), do: :ok

  defp saved(id), do: StreamState.get(StreamState.load(HalC2.Store.path(), id), "project")[id]

  # The other live project whose workspace is `root`, if any.
  defp owner(root, id) do
    Enum.find_value(stored(), fn project ->
      if project["id"] != id and project["workspaceRoot"] == root, do: project["id"]
    end)
  end

  @doc """
  The workspace roots of this MC's projects as stored, a project created a moment
  ago included (`roots/0` follows the sidebar, which catches up after).
  """
  def stored_roots, do: Enum.map(stored(), & &1["workspaceRoot"])

  @doc "This MC's projects not deleted, as stored."
  def stored do
    path = HalC2.Store.path()

    for %{id: id, kind: "project"} <- HalC2.Store.list_streams(path),
        project = StreamState.get(StreamState.load(path, id), "project")[id],
        project && project["deletedAt"] == nil,
        do: project
  end

  # The project's threads not yet deleted, archived ones included. Without the shell
  # (`HalC2.ProjectCommand` on a stopped MC) from its rows as stored.
  defp threads(id) do
    rows =
      if Process.whereis(HalC2.Shell),
        do: HalC2.Shell.query(mc: :local, kind: "thread", where: %{"projectId" => id}),
        else:
          for(
            {tid, kind, row} <- HalC2.Store.list_shell(HalC2.Store.path()),
            do: {{nil, tid}, {kind, row}}
          )

    for {{_mc, thread_id}, {"thread", %{"projectId" => ^id} = row}} <- rows,
        row["deletedAt"] == nil,
        do: thread_id
  end

  defp delete_threads(threads, command_id) do
    Enum.reduce_while(threads, :ok, fn thread_id, :ok ->
      command = %{
        "type" => "thread.delete",
        "threadId" => thread_id,
        "commandId" => "#{command_id}:delete-thread:#{thread_id}"
      }

      case HalC2.Orchestration.dispatch(command) do
        {:ok, _} -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  # The contracts' `Project`: stored entities drop null fields, and projects
  # imported from an earlier install's log name their id `projectId`.
  defp contract(project) do
    optional =
      Map.take(
        project,
        ~w(repositoryIdentity faviconPath projectIcon defaultThreadEnvMode autoPull
           pinnedAt archivedAt)
      )

    Map.merge(optional, %{
      "id" => project["id"] || project["projectId"],
      "title" => project["title"],
      "workspaceRoot" => project["workspaceRoot"],
      "defaultModelSelection" => project["defaultModelSelection"],
      "trusted" => Map.get(project, "trusted", true) != false,
      "scripts" => project["scripts"] || [],
      "createdAt" => project["createdAt"],
      "updatedAt" => project["updatedAt"],
      "deletedAt" => project["deletedAt"]
    })
  end

  @doc """
  Brings projects whose settings say `defaultAutoPull` up to date at boot. Only a
  clean checkout on its default branch with an upstream,
  nothing of its own to push, and something new to pull. Each checkout is pulled
  once however many projects share it; a failure is logged and skipped. An MC without
  automatic actions (`HAL_C2_MC_NO_AUTO_ACTIONS`) pulls nothing.
  """
  def auto_pull do
    roots =
      for {{_mc, _id}, {"project", project}} <-
            HalC2.Shell.query(mc: :local, kind: "project"),
          Application.get_env(:hal_c2, :auto_actions, true),
          project["deletedAt"] == nil,
          HalC2.Settings.for_project(project["id"])["defaultAutoPull"] == true,
          uniq: true,
          do: project["workspaceRoot"]

    for root <- roots do
      local = HalC2.Vcs.local_status(root)

      with %{"isRepo" => true, "isDefaultRef" => true, "hasWorkingTreeChanges" => false} <-
             local,
           %{"hasUpstream" => true, "aheadCount" => 0, "behindCount" => behind} when behind > 0 <-
             HalC2.Vcs.remote_status(root, fetch: true, fetch_wait: :infinity),
           {:error, error} <- HalC2.Vcs.pull(%{"cwd" => root}, unattended: true) do
        require Logger
        Logger.warning("automatic pull of #{root} failed: #{inspect(error)}")
      end
    end

    :ok
  end

  @doc """
  The id of this MC's project a directory belongs to: a thread's worktree, the
  project whose workspace holds it (the deepest one), or that of another checkout of
  the repository it is a linked worktree of. Nil when none does.
  """
  def at(path) do
    with {id, _root} <- place(path), do: id
  end

  @doc """
  The project of `at/1` with the folder of it that holds `path`: the thread's worktree,
  the project's workspace, or the checkout. `{id, root}`, or nil.
  """
  @spec place(term) :: {String.t(), String.t()} | nil
  def place(path) when is_binary(path) do
    path = Path.expand(path)

    worktree =
      Enum.find_value(
        HalC2.Shell.query(mc: :local, kind: "thread", present: "worktreePath"),
        fn
          {_key, {"thread", %{"worktreePath" => root, "projectId" => id}}}
          when is_binary(root) ->
            if within?(path, root), do: {id, root}

          _ ->
            nil
        end
      )

    worktree || in_workspace(path, workspaces())
  end

  def place(_path), do: nil

  @doc """
  Whether a folder is, or is inside, the folder of a review that runs in a sandbox. The
  review's agent works there for whoever wrote the pull request, so nothing outside the
  sandbox may take its configuration from it: no provider is started in it, and none of
  its settings or skills are read.
  """
  @spec sandboxed_review?(String.t()) :: boolean
  def sandboxed_review?(path) do
    path = Path.expand(path)

    Enum.any?(
      HalC2.Shell.query(mc: :local, kind: "thread", present: ["worktreePath", "plugin"]),
      fn
        {_key, {"thread", %{"worktreePath" => root, "plugin" => %{"sandboxed" => true}}}}
        when is_binary(root) ->
          within?(path, root)

        _ ->
          false
      end
    )
  end

  @doc "`{root, id}` of every live project of this MC."
  @spec workspaces() :: [{String.t(), String.t()}]
  def workspaces do
    for {_key, {"project", %{"workspaceRoot" => root, "id" => id} = row}} <-
          HalC2.Shell.query(mc: :local, kind: "project", present: "workspaceRoot"),
        is_binary(root) and row["deletedAt"] == nil,
        do: {root, id}
  end

  # The paths are compared as they are written, and only when that finds none with their
  # links followed, as git gives them.
  defp in_workspace(path, workspaces) do
    with nil <- holding(path, workspaces) do
      real = &(HalC2.Paths.canonical(&1) || &1)
      path = real.(path)
      workspaces = for {root, id} <- workspaces, do: {real.(root), id}
      holding(path, workspaces) || in_worktree(path, workspaces)
    end
  end

  defp holding(path, workspaces) do
    workspaces
    |> Enum.filter(fn {root, _id} -> within?(path, root) end)
    |> Enum.max_by(fn {root, _id} -> byte_size(root) end, fn -> nil end)
    |> then(&with({root, id} <- &1, do: {id, root}))
  end

  # A linked worktree is in no workspace and, until a thread is recorded in it, in no
  # thread's either. Its project is the one that has the same folder in another checkout
  # of the repository, else the one nearest that checkout's root.
  defp in_worktree(path, workspaces) do
    with {top, repository, true} <- HalC2.AgentSessions.checkout_of(path) do
      here = below(path, top)

      candidates =
        for {root, id} <- workspaces,
            {other, ^repository, _linked?} when other != top <-
              [HalC2.AgentSessions.checkout_of(root)],
            do: {below(root, other), id}

      candidates
      |> Enum.max_by(
        fn {folder, _id} ->
          if List.starts_with?(here, folder), do: length(folder), else: -length(folder)
        end,
        fn -> nil end
      )
      |> then(&with({_folder, id} <- &1, do: {id, top}))
    else
      _ -> nil
    end
  end

  # The folders from `top` down to `path`, which is `top` or in it.
  defp below(path, top), do: Enum.drop(Path.split(path), length(Path.split(top)))

  @doc "Every folder of this MC's projects: thread worktrees and live project workspaces."
  def roots do
    worktrees =
      for {{_mc, _id}, {"thread", row}} <-
            HalC2.Shell.query(mc: :local, kind: "thread", present: "worktreePath"),
          is_binary(row["worktreePath"]),
          do: row["worktreePath"]

    worktrees ++ for({root, _id} <- workspaces(), do: root)
  end

  defp within?(path, root) do
    root = Path.expand(root)
    path == root or String.starts_with?(path, root <> "/")
  end

  @doc """
  Folders matching a partly typed path: the folders in its parent whose names start
  with its last segment, or every folder inside it when it ends with a separator.
  Hidden folders show only when asked for. A path that finds nothing as it was typed
  is looked up again without the spaces and newlines around it.
  """
  @spec browse(map) :: {:ok, map} | {:error, String.t()}
  def browse(%{"partialPath" => partial} = input) do
    trimmed = String.trim(partial)

    case matching_folders(partial, input["cwd"]) do
      {:ok, %{"entries" => [_ | _]}} = found -> found
      _ when trimmed not in ["", partial] -> matching_folders(trimmed, input["cwd"])
      nothing -> nothing
    end
  end

  defp matching_folders(partial, cwd) do
    with {:ok, resolved} <- browse_target(partial, cwd) do
      whole_dir? = String.ends_with?(partial, "/") or partial in ["~", "./", "../", ".", ".."]
      parent = if whole_dir?, do: resolved, else: Path.dirname(resolved)
      prefix = if whole_dir?, do: "", else: Path.basename(resolved)
      show_hidden = whole_dir? or String.starts_with?(prefix, ".")

      case File.ls(parent) do
        {:ok, names} ->
          entries =
            if HalC2.Workspace.mc_protected?(parent) do
              []
            else
              for name <- Enum.sort(names),
                  String.starts_with?(String.downcase(name), String.downcase(prefix)),
                  show_hidden or not String.starts_with?(name, "."),
                  # A folder named only with spaces cannot be a project, or be sent.
                  String.trim(name) != "",
                  File.dir?(Path.join(parent, name)),
                  not HalC2.Workspace.mc_protected?(Path.join(parent, name)),
                  do: %{"name" => name, "fullPath" => Path.join(parent, name)}
            end

          {:ok, %{"parentPath" => parent, "entries" => entries}}

        {:error, reason} when reason in [:eacces, :eperm] ->
          {:ok, %{"parentPath" => parent, "entries" => []}}

        {:error, reason} ->
          {:error, "The folder '#{parent}' could not be read: #{:file.format_error(reason)}"}
      end
    end
  end

  # Where a typed path points. `~` is the home folder; `./` and `../` paths start
  # from the current project's folder, so they need one; a Windows drive or UNC
  # path is refused on a host that is not Windows.
  defp browse_target(partial, cwd) do
    os = browse_os()

    cond do
      os != :windows and Regex.match?(~r{^([a-zA-Z]:[\\/]|\\\\)}, partial) ->
        {:error, "Windows-style workspace path '#{partial}' is not supported on '#{os_name()}'."}

      dot_relative?(partial) and cwd in [nil, ""] ->
        {:error, "A current project is required to browse relative workspace path '#{partial}'."}

      dot_relative?(partial) ->
        {:ok, Path.expand(partial, cwd)}

      true ->
        {:ok, partial |> expand() |> Path.expand(cwd || home())}
    end
  end

  defp dot_relative?(path), do: path in [".", ".."] or String.starts_with?(path, ["./", "../"])

  defp browse_os do
    case Application.get_env(:hal_c2, :os_type, :os.type()) do
      {:win32, _} -> :windows
      _ -> :posix
    end
  end

  defp os_name do
    case Application.get_env(:hal_c2, :os_type, :os.type()) do
      {_, name} -> to_string(name)
      _ -> "unix"
    end
  end

  @doc """
  The folder a user typed or pasted as `text`, stored as `workspace_root/1` says: exactly
  the one written when it is there, else the one without the spaces and newlines around it.
  """
  @spec typed_folder(String.t()) :: String.t()
  def typed_folder(text) do
    exact = workspace_root(text)
    trimmed = text |> String.trim() |> workspace_root()

    if trimmed == "" or (not relative?(exact) and File.dir?(exact)),
      do: exact,
      else: trimmed
  end

  @doc """
  Resolves and validates a user-supplied folder path for a new project without touching
  the filesystem. Enforces the same path rules as `project.create`.
  """
  @spec validate_new_folder(String.t()) :: {:ok, String.t()} | {:error, String.t()}
  def validate_new_folder(text) when is_binary(text) do
    root = typed_folder(text)

    cond do
      root == "" ->
        {:error, "a workspace folder is required"}

      String.contains?(root, <<0>>) ->
        {:error, "Invalid directory path."}

      relative?(root) ->
        {:error, relative_error(root)}

      nameless?(root) ->
        {:error, nameless_error()}

      HalC2.Workspace.mc_own_dir?(root) ->
        {:error, "#{root} is inside the MC's own directories"}

      owner = owner(root, nil) ->
        {:error, "Workspace #{root} already belongs to project #{owner}."}

      worktree_container?(root) ->
        {:error, container_error(root)}

      true ->
        {:ok, root}
    end
  end

  # A project told the folder it already has keeps it, though the folder is gone: the one
  # beside it without the spaces is another folder.
  defp updated_root(id, given) do
    root = workspace_root(given)
    if root == saved(id)["workspaceRoot"], do: root, else: typed_folder(given)
  end

  # A project's folder as stored: `~` is this MC's home and `.`/`..` are resolved. A
  # relative path stays as typed, for `relative?/1` to refuse: it has no meaning here.
  defp workspace_root(""), do: ""

  defp workspace_root(path) do
    path = expand(path)
    if relative?(path), do: path, else: Path.expand(path)
  end

  defp relative_root(%{"workspaceRoot" => root}) when is_binary(root) do
    cond do
      root == "" ->
        {:refused, "a workspace folder is required"}

      relative?(root) ->
        {:refused, relative_error(root)}

      nameless?(root) ->
        {:refused, nameless_error()}

      HalC2.Workspace.mc_own_dir?(root) ->
        {:refused, "#{root} is inside the MC's own directories"}

      true ->
        nil
    end
  end

  defp relative_root(_), do: nil

  # A project already in such a folder keeps it, so an update naming it is not refused.
  defp moved_to_container(root, id) do
    if saved(id)["workspaceRoot"] != root and worktree_container?(root),
      do: {:refused, container_error(root)}
  end

  defp container_error(root) do
    "#{root} holds a repository's worktrees but is not a checkout itself. " <>
      "Add one of its worktrees as the project instead."
  end

  # Whether `root` holds a repository (its `.git`, or one its `.git` file names inside it)
  # and linked worktrees of it, but no checkout of its own: every checkout has an index.
  # Anything git does not say for certain is an ordinary folder.
  defp worktree_container?(root) do
    real = HalC2.Workspace.real(root)

    File.exists?(Path.join(root, ".git")) and
      HalC2.Git.bounded(10_000, fn ->
        with {:ok, out} <-
               HalC2.Git.ok(root, ~w(rev-parse --is-bare-repository --absolute-git-dir)),
             [bare, git_dir] <- String.split(out, "\n", trim: true),
             true <- within?(HalC2.Workspace.real(git_dir), real),
             false <- File.exists?(Path.join(git_dir, "index")),
             # A repository with no commit yet has no index either.
             true <-
               bare == "true" or
                 match?({:ok, _}, HalC2.Git.ok(root, ~w(rev-parse -q --verify HEAD^{commit}))),
             {:ok, list} <- HalC2.Git.ok(root, ~w(worktree list --porcelain -z)) do
          # The first entry is the repository itself.
          list
          |> String.split("\0\0", trim: true)
          |> Enum.drop(1)
          |> Enum.any?(fn "worktree " <> entry ->
            path = entry |> String.split("\0") |> hd()
            File.dir?(path) and within?(HalC2.Workspace.real(path), real)
          end)
        else
          _ -> false
        end
      end) == {:ok, true}
  end

  defp relative?(path), do: path != "" and Path.type(path) != :absolute

  defp nameless?(root) do
    name = Path.basename(root)
    name != "" and String.trim(name) == ""
  end

  defp nameless_error, do: "A folder named only with spaces cannot be a project."

  defp make_missing_dirs!(dir) do
    with {:error, reason} <- HalC2.Paths.mkdir_missing(dir),
         do: raise(File.Error, reason: reason, action: "make directory (with -p)", path: dir)
  end

  defp relative_error(path),
    do: "Workspace #{path} is not an absolute path. Use a full path or one starting with ~/."

  # Why an icon or a script in `fields` cannot be saved, or nil. A script's id
  # doubles as its shortcut, so a new one must be sayable as one; ids already
  # saved stay editable even if they no longer fit.
  defp shape_refusal(fields, existing_script_ids) do
    icon_refusal(fields["projectIcon"]) || script_refusal(fields["scripts"], existing_script_ids)
  end

  defp icon_refusal(%{"kind" => "monogram", "text" => text}), do: monogram_refusal(text)

  defp icon_refusal(%{"kind" => "lucide"} = icon),
    do: monogram_refusal(icon["monogramText"] || icon["monogram"])

  defp icon_refusal(_icon), do: nil

  defp monogram_refusal(text) when is_binary(text) do
    if length(String.graphemes(text)) > 2,
      do: "Project monograms must contain at most two characters."
  end

  defp monogram_refusal(_text), do: nil

  defp one_on_settle(%{"scripts" => scripts} = project, current),
    do: %{project | "scripts" => HalC2.ProjectScripts.one_on_settle(scripts, current["scripts"])}

  defp one_on_settle(project, _current), do: project

  defp script_refusal(scripts, existing) when is_list(scripts) do
    Enum.find_value(scripts, fn
      %{"id" => id} ->
        if id not in existing and
             not (is_binary(id) and Regex.match?(~r/\A[a-z0-9][a-z0-9-]{0,23}\z/, id)) do
          shown = if is_binary(id), do: id, else: inspect(id)

          "Script ID '#{shown}' must be 1-24 lowercase letters, digits or hyphens, " <>
            "starting with a letter or digit."
        end

      _other ->
        nil
    end)
  end

  defp script_refusal(_scripts, _existing), do: nil

  defp expand("~"), do: home()
  defp expand("~/" <> rest), do: Path.join(home(), rest)
  defp expand(path), do: path

  # `$HOME` as the process sees it now.
  defp home, do: System.get_env("HOME") || System.user_home!()
end

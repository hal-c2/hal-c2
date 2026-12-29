defmodule HalC2.Test.FakePullRequest do
  @moduledoc """
  One pull request as four hosts have it (GitHub, GitLab, Azure DevOps and Forgejo), for
  tests of what an action does when the pull request moves around it. It keeps its commits
  and what each has of every file, what was merged and by whom, and the files marked
  viewed on GitHub. `gh`, `glab` and `az` are a small script that hands each call to this
  process, and Forgejo's API is served by it, so a push can land before any one request
  (`push_before/2`).

  The hosts answer as they do for real: `gh` says nothing is wrong when the pull request is
  merged already, `az` merges whatever the head is, and GitLab and Forgejo answer 409 to a
  commit that is not the head, and Forgejo an error to a merge whose branch it cannot delete.
  """
  use GenServer

  alias HalC2.Projects

  @number 5
  @hosts %{
    "github" => {"github.com", "acme/widgets", "https://github.com/acme/widgets.git"},
    "gitlab" => {"gitlab.com", "acme/shop", "https://gitlab.com/acme/shop.git"},
    "azure-devops" =>
      {"dev.azure.com", "acme/shop/_git/web", "https://dev.azure.com/acme/shop/_git/web"},
    "forgejo" => {"codeberg.org", "acme/forge", "https://codeberg.org/acme/forge.git"}
  }

  @doc "The reference of the pull request on `host`, as a client names it."
  def ref(host) do
    {name, repository, _} = @hosts[host]
    %{"projectId" => host, "host" => name, "repository" => repository, "number" => @number}
  end

  @doc "The id of the pull request's `n`th commit; its first head is 1."
  def commit(n),
    do: n |> Integer.to_string(16) |> String.downcase() |> String.pad_leading(40, "c0")

  def child_spec(opts), do: %{id: __MODULE__, start: {__MODULE__, :start_link, [opts]}}

  @doc """
  Starts it with one commit. Options: `:files`, what that commit has (`%{path => version}`,
  a path it does not have left out), and `:undeletable`, for a merge that cannot delete its
  branch, which Forgejo is asked to do.
  """
  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc """
  Makes a project of each host in `dir` and points the MC at this pull request, through
  `put_env.(key, value)` and `put_system_env.(name, value)`, which undo it afterwards.
  """
  def install(dir, put_env, put_system_env) do
    for {command, key} <- [{"gh", :gh_command}, {"glab", :glab_command}, {"az", :az_command}],
        do: put_env.(key, write_cli(dir, command))

    keys = Path.join(dir, "keys.json")
    token = %{"codeberg.org" => %{"type" => "Application", "token" => "t0ken"}}
    File.write!(keys, JSON.encode!(%{"hosts" => token}))
    fj = Path.join(dir, "fj")
    File.write!(fj, "#!/bin/sh\nexit 0\n")
    File.chmod!(fj, 0o755)
    put_env.(:fj_command, fj)
    put_env.(:fj_keys_paths, [keys])
    port = GenServer.call(__MODULE__, :api_port)
    put_system_env.("HAL_C2_FORGEJO_API_BASE_URL", "http://127.0.0.1:#{port}")

    for {id, {_, _, remote}} <- @hosts do
      root = Path.join(dir, id)
      File.mkdir_p!(root)
      {_, 0} = System.cmd("git", ~w(init -q -b main), cd: root)
      {_, 0} = System.cmd("git", ["remote", "add", "origin", remote], cd: root)

      {:ok, _} =
        Projects.mutate(%{
          "type" => "project.create",
          "projectId" => id,
          "title" => id,
          "workspaceRoot" => root
        })

      HalC2.Streams.flush_shell(id)
    end

    {:ok, nil} = HalC2.PullRequests.invalidate(%{})
    :ok
  end

  @doc """
  Pushes a commit, a new head: `changes` are the paths it touches, `%{path => version}`,
  with `nil` for one it deletes. A merged pull request takes no more commits.
  """
  def push(changes \\ %{}), do: GenServer.call(__MODULE__, {:push, changes})

  @doc "Pushes `changes` just before the `nth` request from now."
  def push_before(nth, changes), do: GenServer.call(__MODULE__, {:push_before, nth, changes})

  @doc "Pushes now what `push_before/2` still holds, its request having never come."
  def push_waiting, do: GenServer.call(__MODULE__, :push_waiting)

  @doc "Somebody else merges the pull request, at the head it has."
  def merge_elsewhere, do: GenServer.call(__MODULE__, :merge_elsewhere)

  @doc """
  What becomes of the next merge: `:refused` by the host for a reason of its own, or
  `:lost`, carried out but answered with an error. `:unanswered` is GitLab saying nothing
  of the project's files, once. `nil` takes back one that has not happened.
  """
  def fail(fault), do: GenServer.call(__MODULE__, {:fail, fault})

  @doc """
  Whether the base branch still waits for something, on GitHub: only then does it take
  auto-merge, and `HalC2.PullRequests.GitHub.act/6` leave a merge to `gh`.
  """
  def waits(waits?), do: GenServer.call(__MODULE__, {:waits, waits?})

  @doc """
  What there is: `head` (a commit's number), `merged` (nil, or `{commit number, :user |
  :other}`), `auto` (the commit auto-merge was arranged at, or nil), `files` (what each
  commit has, `%{number => %{path => version}}`), and `asked`, the requests so far as
  `{host, what}`.
  """
  def state do
    state = GenServer.call(__MODULE__, :state)
    %{Map.take(state, [:head, :merged, :auto, :files, :asked]) | asked: Enum.reverse(state.asked)}
  end

  # --- the process ----------------------------------------------------------------

  @impl true
  def init(opts) do
    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}, backlog: 64])

    server = self()
    spawn_link(fn -> accept(listener, server) end)

    {:ok, api} =
      Bandit.start_link(
        plug: {__MODULE__.Api, server},
        port: 0,
        ip: :loopback,
        startup_log: false
      )

    {:ok, {_, api_port}} = ThousandIsland.listener_info(api)

    {:ok,
     %{
       listener: listener,
       api_port: api_port,
       head: 1,
       files: %{1 => opts[:files] || %{}},
       undeletable: opts[:undeletable] == true,
       merged: nil,
       auto: nil,
       viewed: %{},
       waiting: nil,
       fault: nil,
       waits?: false,
       asked: []
     }}
  end

  defp write_cli(dir, name) do
    path = Path.join(dir, name)
    port = GenServer.call(__MODULE__, :cli_port)

    File.write!(path, """
    #!/usr/bin/env bash
    # One line of arguments and one of stdin go to the test, which answers with the exit
    # code on a line and then the output.
    export LC_ALL=C
    IFS=$'\\x1f'; args="#{name}$IFS$*"
    in=""
    for arg in "$@"; do [ "$arg" = "-" ] && in=$(cat); done
    exec 3<>/dev/tcp/127.0.0.1/#{port} || exit 1
    printf '%s\\n%s\\n' "${args//$'\\n'/ }" "${in//$'\\n'/ }" >&3
    IFS= read -r code <&3 || exit 1
    if [ "$code" = 0 ]; then cat <&3; else cat <&3 >&2; fi
    exit "$code"
    """)

    File.chmod!(path, 0o755)
    path
  end

  defp accept(listener, server) do
    case :gen_tcp.accept(listener) do
      {:ok, socket} ->
        [args, input] = lines(socket, "")
        [cli | args] = String.split(args, "\x1f")
        {code, out} = GenServer.call(server, {:asked, cli, args, input}, :infinity)
        :gen_tcp.send(socket, "#{code}\n#{if is_binary(out), do: out, else: JSON.encode!(out)}")
        :gen_tcp.close(socket)
        accept(listener, server)

      {:error, :closed} ->
        :ok
    end
  end

  defp lines(socket, read) do
    case String.split(read, "\n") do
      [args, input, _] ->
        [args, input]

      _ ->
        case :gen_tcp.recv(socket, 0) do
          {:ok, more} -> lines(socket, read <> more)
          {:error, _} -> ["", ""]
        end
    end
  end

  @impl true
  def handle_call(:cli_port, _from, state) do
    {:ok, port} = :inet.port(state.listener)
    {:reply, port, state}
  end

  def handle_call(:api_port, _from, state), do: {:reply, state.api_port, state}
  def handle_call(:state, _from, state), do: {:reply, state, state}
  def handle_call({:fail, fault}, _from, state), do: {:reply, :ok, %{state | fault: fault}}
  def handle_call({:waits, waits?}, _from, state), do: {:reply, :ok, %{state | waits?: waits?}}
  def handle_call({:push, changes}, _from, state), do: {:reply, :ok, pushed(state, changes)}

  def handle_call({:push_before, nth, changes}, _from, state),
    do: {:reply, :ok, %{state | waiting: {nth, changes}}}

  def handle_call(:push_waiting, _from, %{waiting: {_, changes}} = state),
    do: {:reply, :ok, pushed(%{state | waiting: nil}, changes)}

  def handle_call(:push_waiting, _from, state), do: {:reply, :ok, state}

  def handle_call(:merge_elsewhere, _from, state),
    do: {:reply, :ok, %{state | merged: state.merged || {state.head, :other}}}

  # `glab` reads its token from its own settings: no request, and nothing moves before it.
  def handle_call({:asked, "glab", ["config", "get", "token" | _], _input}, _from, state),
    do: {:reply, {0, "glpat-fake"}, state}

  def handle_call({:asked, cli, args, input}, _from, state) do
    state =
      case state.waiting do
        {1, changes} -> pushed(%{state | waiting: nil}, changes)
        {nth, changes} -> %{state | waiting: {nth - 1, changes}}
        nil -> state
      end

    line = Enum.join(args, " ")
    body = if input == "", do: %{}, else: JSON.decode!(input)
    {answer, state} = answer(cli, args, line, body, state)
    {:reply, answer, %{state | asked: [{cli, asked(line, body)} | state.asked]}}
  end

  defp asked(_line, %{"query" => query}), do: query
  defp asked(line, _body), do: line

  defp pushed(%{merged: nil} = state, changes) do
    files =
      Enum.reduce(changes, state.files[state.head], fn
        {path, nil}, files -> Map.delete(files, path)
        {path, version}, files -> Map.put(files, path, version)
      end)

    head = state.head + 1
    %{state | head: head, files: Map.put(state.files, head, files)}
  end

  defp pushed(state, _changes), do: state

  # --- GitHub ---------------------------------------------------------------------

  defp answer("gh", _args, "pr merge 5 " <> flags, _body, state) do
    named = Regex.run(~r/--match-head-commit[= ](\S+)/, flags)

    if state.merged != nil,
      do: {{0, ""}, state},
      else: github_merge(state, flags =~ "--auto", named && Enum.at(named, 1))
  end

  defp answer("gh", _args, "pr view 5 " <> _, _body, state),
    do: {{0, %{"headRefOid" => commit(state.head), "state" => github_state(state)}}, state}

  defp answer(
         "gh",
         _args,
         "api graphql " <> _,
         %{"query" => "mutation" <> _ = query, "variables" => %{"method" => _} = variables},
         state
       ) do
    auto? = query =~ "enablePullRequestAutoMerge("
    name = if auto?, do: "enablePullRequestAutoMerge", else: "mergePullRequest"

    case github_merge(state, auto?, variables["head"]) do
      {{0, _}, state} ->
        merged_at = if state.merged, do: "2026-09-20T00:00:00Z"

        pull = %{
          "state" => github_state(state),
          "isDraft" => false,
          "updatedAt" => "2026-09-20T00:00:00Z",
          "mergedAt" => merged_at,
          "closedAt" => merged_at,
          "headRefOid" => commit(state.head),
          "autoMergeRequest" => if(auto?, do: %{"mergeMethod" => variables["method"]})
        }

        {{0, %{"data" => %{name => %{"pullRequest" => pull}}}}, state}

      refused ->
        refused
    end
  end

  defp answer(
         "gh",
         _args,
         "api graphql " <> _,
         %{"query" => "mutation" <> _ = query} = body,
         state
       ) do
    viewed =
      Regex.scan(~r/(unmark|mark)FileAsViewed\(input: \{[^}]*path: \$(\w+)/, query)
      |> Enum.reduce(state.viewed, fn
        [_, "mark", name], viewed ->
          path = body["variables"][name]
          Map.put(viewed, path, version(state, state.head, path))

        [_, "unmark", name], viewed ->
          Map.delete(viewed, body["variables"][name])
      end)

    {{0, %{"data" => %{}}}, %{state | viewed: viewed}}
  end

  defp answer(
         "gh",
         _args,
         "api graphql " <> _,
         %{"query" => query, "variables" => variables},
         state
       ) do
    repository =
      cond do
        query =~ "viewerViewedState" ->
          nodes =
            for {path, seen} <- state.viewed do
              now = version(state, state.head, path)

              %{
                "path" => path,
                "viewerViewedState" => if(seen == now, do: "VIEWED", else: "DISMISSED")
              }
            end

          %{"pullRequest" => %{"files" => %{"nodes" => nodes}}}

        query =~ "on Tree" ->
          objects(query, variables, state)

        true ->
          %{
            "mergeCommitAllowed" => true,
            "squashMergeAllowed" => true,
            "rebaseMergeAllowed" => true,
            "autoMergeAllowed" => true,
            "viewerPermission" => "WRITE",
            "pullRequest" => %{
              "id" => "PR_5",
              "headRefOid" => commit(state.head),
              "state" => github_state(state),
              "isDraft" => false,
              "isMergeQueueEnabled" => false,
              "mergeStateStatus" => if(state.waits?, do: "BLOCKED", else: "CLEAN"),
              "viewerCanUpdate" => true,
              "viewerDidAuthor" => false
            }
          }
      end

    {{0, %{"data" => %{"repository" => repository}}}, state}
  end

  defp answer("gh", _args, "api user" <> _, _body, state),
    do: {{0, %{"id" => 7, "login" => "octo"}}, state}

  # --- GitLab ---------------------------------------------------------------------

  defp answer("glab", _args, "api user" <> _, _body, state),
    do: {{0, %{"id" => 7, "username" => "octo"}}, state}

  defp answer(
         "glab",
         _args,
         "api projects/acme%2Fshop/merge_requests/5/merge --method PUT " <> _,
         body,
         state
       ) do
    cond do
      state.merged != nil ->
        {{1, "glab: 405 Method Not Allowed (HTTP 405)"}, state}

      body["sha"] not in [nil, commit(state.head)] ->
        {{1, "glab: SHA does not match HEAD of source branch: #{commit(state.head)} (HTTP 409)"},
         state}

      true ->
        merge(state, {0, %{"state" => "merged"}}, {1, "glab: Branch cannot be merged (HTTP 422)"})
    end
  end

  defp answer("glab", _args, "api projects/acme%2Fshop/merge_requests/5" <> _, _body, state) do
    refs = %{"base_sha" => commit(0), "start_sha" => commit(0), "head_sha" => commit(state.head)}

    mr = %{
      "iid" => 5,
      "state" => if(state.merged, do: "merged", else: "opened"),
      "sha" => commit(state.head),
      "diff_refs" => refs
    }

    {{0, mr}, state}
  end

  defp answer("glab", _args, "api graphql " <> _, _body, %{fault: :unanswered} = state),
    do: {{0, %{"data" => %{"project" => nil}}}, %{state | fault: nil}}

  # A commit GitLab does not have is answered like one that has none of the files.
  defp answer("glab", _args, "api graphql " <> query, _body, state) do
    [_, ref, paths] = Regex.run(~r/blobs\(ref: "([^"]*)", paths: (\[[^\]]*\])\)/, query)

    nodes =
      for path <- JSON.decode!(paths),
          version = version(state, number(state, ref), path),
          do: %{"path" => path, "oid" => version}

    blobs = %{"blobs" => %{"nodes" => nodes}}
    {{0, %{"data" => %{"project" => %{"repository" => blobs}}}}, state}
  end

  # --- Azure DevOps ---------------------------------------------------------------

  defp answer("az", _args, "repos pr show --id 5 " <> _, _body, state) do
    pr = %{
      "pullRequestId" => 5,
      "title" => "Add tax",
      "status" => if(state.merged, do: "completed", else: "active"),
      "lastMergeSourceCommit" => %{"commitId" => commit(state.head)},
      "repository" => %{"name" => "web", "project" => %{"name" => "shop"}}
    }

    {{0, pr}, state}
  end

  defp answer("az", args, "repos pr update --id 5 " <> _, _body, state) do
    cond do
      state.merged != nil -> {{1, "ERROR: The pull request is not active."}, state}
      "--auto-complete" in args -> {{0, "{}"}, %{state | auto: state.head}}
      true -> merge(state, {0, "{}"}, {1, "ERROR: A policy is not met."})
    end
  end

  # --- Forgejo --------------------------------------------------------------------

  defp answer("forgejo", _args, "GET /api/v1/user", _body, state),
    do: {{200, %{"login" => "octo"}}, state}

  defp answer("forgejo", _args, "GET /api/v1/repos/acme/forge", _body, state) do
    repo = %{
      "permissions" => %{"pull" => true, "push" => true},
      "default_delete_branch_after_merge" => state.undeletable
    }

    {{200, repo}, state}
  end

  defp answer("forgejo", _args, "GET /api/v1/repos/acme/forge/pulls/5", _body, state) do
    pull = %{
      "number" => 5,
      "state" => if(state.merged, do: "closed", else: "open"),
      "merged" => state.merged != nil,
      "user" => %{"login" => "hubot"},
      "head" => %{"ref" => "tax", "sha" => commit(state.head)},
      "base" => %{"ref" => "main", "sha" => commit(0)}
    }

    {{200, pull}, state}
  end

  defp answer("forgejo", _args, "POST /api/v1/repos/acme/forge/pulls/5/merge", body, state) do
    cond do
      state.merged != nil ->
        {{405, %{"message" => "PR already merged"}}, state}

      body["head_commit_id"] not in [nil, "", commit(state.head)] ->
        {{409, %{"message" => "head out of date"}}, state}

      true ->
        done = if state.undeletable, do: {500, %{"message" => "no"}}, else: {200, %{}}
        merge(state, done, {409, %{"message" => "merge conflict"}})
    end
  end

  defp answer(cli, _args, line, _body, state),
    do: {{if(cli == "forgejo", do: 404, else: 1), "no answer for #{cli} #{line}"}, state}

  # Merges the head for the user, unless the next merge is to be refused.
  defp merge(%{fault: :refused} = state, _done, refused), do: {refused, %{state | fault: nil}}

  defp merge(state, done, {error, _}) do
    lost = {if(error == 409, do: 500, else: error), "the connection was reset"}
    answer = if state.fault == :lost, do: lost, else: done
    {answer, %{state | fault: nil, merged: {state.head, :user}}}
  end

  defp github_merge(state, auto?, named) do
    cond do
      state.merged != nil ->
        {{1, "GraphQL: Pull Request is not mergeable (mergePullRequest)"}, state}

      named not in [nil, commit(state.head)] ->
        {{1,
          "GraphQL: Head branch was modified. Review and try the merge again. (mergePullRequest)"},
         state}

      auto? ->
        {{0, ""}, %{state | auto: state.head}}

      true ->
        merge(state, {0, ""}, {1, "GraphQL: Pull Request is not mergeable (mergePullRequest)"})
    end
  end

  defp github_state(state), do: if(state.merged, do: "MERGED", else: "OPEN")

  # A document that reads what commits have, each `alias: object(...)` by itself: a
  # commit's id, or the entries of a folder it has, and null for what is not there.
  defp objects(query, variables, state) do
    for [_, name, by, value] <-
          Regex.scan(~r/(\w+): object\((oid|expression): ("[^"]*"|\$\w+)\)/, query),
        into: %{} do
      value =
        case value do
          "$" <> variable -> variables[variable]
          quoted -> JSON.decode!(quoted)
        end

      {name, if(by == "oid", do: known(state, value), else: tree(state, value))}
    end
  end

  defp known(state, sha), do: if(number(state, sha), do: %{"oid" => sha})

  defp tree(state, expression) do
    [sha, folder] = String.split(expression, ":", parts: 2)

    entries =
      for {path, version} <- state.files[number(state, sha)] || %{},
          if(Path.dirname(path) == ".", do: "", else: Path.dirname(path)) == folder,
          do: %{"name" => Path.basename(path), "oid" => version, "mode" => 33_188}

    if entries != [], do: %{"entries" => entries}
  end

  defp number(state, sha), do: Enum.find(Map.keys(state.files), &(commit(&1) == sha))
  defp version(state, number, path), do: (state.files[number] || %{})[path]

  defmodule Api do
    @moduledoc false
    @behaviour Plug
    import Plug.Conn

    @impl true
    def init(server), do: server

    @impl true
    def call(conn, server) do
      {:ok, body, conn} = read_body(conn)
      line = "#{conn.method} #{conn.request_path}"
      {status, answer} = GenServer.call(server, {:asked, "forgejo", [line], body}, :infinity)

      conn
      |> put_resp_content_type("application/json")
      |> send_resp(status, JSON.encode!(answer))
    end
  end
end

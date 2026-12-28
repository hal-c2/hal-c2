defmodule HalC2.Test.FakeGitLab do
  @moduledoc """
  A GitLab with one merge request that remembers what is posted to it and what became of
  it, for tests of a review sent in pieces (`HalC2.PullRequests.GitLabReview`) and of the
  actions on it (`HalC2.PullRequests.GitLab.action/5`), which it answers as
  https://docs.gitlab.com/api/merge_requests/ says. Its `glab` is a small script
  (`write_cli/2`) that hands each call to this process, so a test can say what becomes of
  the next writes (`fail/2`), the death of the process that sends them included, and read
  back what the merge request then holds (`state/1`).
  """
  use GenServer

  @user "tanuki"
  @diff "@@ -10,4 +10,6 @@ checkout\n one\n-two\n+two!\n+three\n four\n+five\n six\n"

  @doc "The account `glab` is signed in as."
  def user, do: @user

  @doc "The hunks of `src/cart.ts`, the one file the merge request changes."
  def hunks, do: @diff

  def child_spec(opts), do: %{id: __MODULE__, start: {__MODULE__, :start_link, [opts]}}

  @doc """
  Starts it with a merge request at commit `head-1`. Options: `:version` (GitLab's own,
  "18.9.0-ee"), `:refs` (false: the merge request reports no diff revisions), `:seat`
  (false: it takes one reviewer, and somebody else is it), `:mr` (fields of the merge
  request beside or over what it has), `:squash_option` (the project's, "default_off";
  nil: its settings cannot be read), `:pipeline` (`:running`, or `:passed`),
  `:stated_head` (true: the project merges only at a stated head), `:token` (the one
  `glab` holds for the account; without one, what is read is not kept) and `:branch` (the
  source branch: `:name`, `:in`, its project's path, `:mine`, false when the viewer may not
  remove it, and `:gone`).
  """
  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Writes the `glab` that asks this GitLab into `dir` and returns its path."
  def write_cli(dir) do
    path = Path.join(dir, "glab")
    port = GenServer.call(__MODULE__, :port)

    File.write!(path, """
    #!/usr/bin/env bash
    # One line of arguments and one of stdin go to the test, which answers with the exit
    # code on a line and then the output.
    export LC_ALL=C
    IFS=$'\\x1f'; args="$*"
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

  @doc """
  What becomes of the next writes, in order, `:ok` for each after them:

    * `:ok` - carried out and answered
    * `:refused` - GitLab answers 422 and does nothing
    * `:unsent` / `:lost` - the connection breaks, before or after GitLab carried it out
    * `:pushed` - somebody pushes to the source branch just before it is carried out
    * `{:dies, pid, when}` - `pid` is killed `:before` or `:after` GitLab carries it out
  """
  def fail(faults), do: GenServer.call(__MODULE__, {:fail, faults})

  @doc "The next read of the merge request's notes breaks off unanswered."
  def lose_notes, do: GenServer.call(__MODULE__, :lose_notes)

  @doc "Pushes a commit: the merge request's head becomes `head-<n>`."
  def push, do: GenServer.call(__MODULE__, :push)

  @doc "Pushes a commit to the source branch of a merge request that is done, which keeps its head."
  def push_branch, do: GenServer.call(__MODULE__, :push_branch)

  @doc "The pipeline passes, and GitLab merges what waited on it."
  def pass, do: GenServer.call(__MODULE__, :pass)

  @doc "Merges `fields` into the merge request; a nil `\"sha\"` hides its head."
  def change(fields), do: GenServer.call(__MODULE__, {:change, fields})

  @doc "Somebody else becomes the one reviewer the merge request takes, as with `seat: false`."
  def take_seat, do: GenServer.call(__MODULE__, :take_seat)

  @doc "Somebody else's remark on the merge request."
  def remark(author, body), do: GenServer.call(__MODULE__, {:remark, author, body})

  @doc """
  What the merge request holds: its `notes` in order (`body`, `line`, `position`,
  `author`), `approved` (the commit the user approved, or nil), `changes_requested` (how
  often they asked for changes), `standing` (nil, or "REQUESTED_CHANGES" while their
  request stands), `mr` (its own fields, as the API names them), `merged` (nil, or how it
  was merged: `sha`, `squash`), `rebased` (how often), `branch` (its source branch, or nil
  once deleted) and `writes`, each request that asked for a change, in order.
  """
  def state, do: GenServer.call(__MODULE__, :state)

  # https://docs.gitlab.com/api/branches/
  @written ~U[2026-12-02 08:00:00Z]

  @doc "The id of the project at `path`: the merge request's own, or a fork of it."
  def project_id("acme/shop"), do: 11
  def project_id(_fork), do: 12

  defp branch(opts) do
    Map.merge(
      %{name: "feature/cart", in: "acme/shop", mine: true, at: "head-1", written: @written},
      opts
    )
  end

  defp branch_path(%{name: name, in: project}) do
    name = URI.encode(name, &URI.char_unreserved?/1)
    "projects/#{project_id(project)}/repository/branches/#{name}"
  end

  @impl true
  def init(opts) do
    branch = branch(opts[:branch] || %{})

    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}, backlog: 64])

    server = self()
    spawn_link(fn -> accept(listener, server) end)

    {:ok,
     %{
       listener: listener,
       version: opts[:version] || "18.9.0-ee",
       refs: Keyword.get(opts, :refs, true),
       seat: Keyword.get(opts, :seat, true),
       head: 1,
       next: 100,
       notes: [],
       said: [],
       approved: nil,
       changes_requested: 0,
       standing: nil,
       mr:
         Map.merge(
           %{
             "title" => "Cart totals",
             "state" => "opened",
             "draft" => false,
             "merge_when_pipeline_succeeds" => false,
             "squash_on_merge" => false,
             "diverged_commits_count" => 0,
             "source_project_id" => project_id(branch.in),
             "source_branch" => branch.name,
             "user" => %{"can_merge" => true}
           },
           opts[:mr] || %{}
         ),
       squash_option: Keyword.get(opts, :squash_option, "default_off"),
       pipeline: opts[:pipeline] || :passed,
       stated_head: opts[:stated_head] || false,
       token: opts[:token],
       source: branch.in,
       branch: if(not Map.get(branch, :gone, false), do: branch),
       merged: nil,
       rebased: 0,
       writes: [],
       faults: [],
       notes_lost: false
     }}
  end

  defp accept(listener, server) do
    case :gen_tcp.accept(listener) do
      {:ok, socket} ->
        [args, input] = lines(socket, "")

        {code, out} =
          GenServer.call(server, {:glab, String.split(args, "\x1f"), input}, :infinity)

        :gen_tcp.send(socket, "#{code}\n#{out}")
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
  def handle_call(:port, _from, state) do
    {:ok, port} = :inet.port(state.listener)
    {:reply, port, state}
  end

  def handle_call({:fail, faults}, _from, state), do: {:reply, :ok, %{state | faults: faults}}

  def handle_call(:lose_notes, _from, state), do: {:reply, :ok, %{state | notes_lost: true}}

  # GitLab keeps an approval through a push unless the project says otherwise.
  def handle_call(:push, _from, state), do: {:reply, :ok, %{state | head: state.head + 1}}

  def handle_call(:push_branch, _from, state), do: {:reply, :ok, push_branch(state)}

  def handle_call(:pass, _from, state) do
    state = %{state | pipeline: :passed}
    armed? = state.mr["merge_when_pipeline_succeeds"] and state.mr["state"] == "opened"
    {:reply, :ok, if(armed?, do: merged(state), else: state)}
  end

  def handle_call({:change, fields}, _from, state),
    do: {:reply, :ok, update_in(state.mr, &Map.merge(&1, fields))}

  def handle_call(:take_seat, _from, state), do: {:reply, :ok, %{state | seat: false}}

  def handle_call({:remark, author, body}, _from, state),
    do: {:reply, :ok, elem(note(state, author, body, nil), 1)}

  def handle_call(:state, _from, state) do
    held =
      Map.take(state, [
        :notes,
        :approved,
        :changes_requested,
        :standing,
        :mr,
        :merged,
        :rebased,
        :branch,
        :writes
      ])

    {:reply, %{held | writes: Enum.reverse(held.writes)}, state}
  end

  def handle_call({:glab, ["api", path | rest], input}, _from, state) do
    body = if input == "", do: headers(rest), else: JSON.decode!(input)
    path = String.replace(path, ~r/^projects\/[^\/]+\/merge_requests\/\d+/, "mr")

    cond do
      "--method" in rest ->
        write(path, body, state)

      state.notes_lost and String.starts_with?(path, "mr/notes") ->
        {:reply, {1, broken(path)}, %{state | notes_lost: false}}

      true ->
        {:reply, read(path, body, rest, state), state}
    end
  end

  def handle_call({:glab, ["config", "get", "token" | _], _input}, _from, %{token: token} = state)
      when is_binary(token),
      do: {:reply, {0, token <> "\n"}, state}

  def handle_call({:glab, args, _input}, _from, state),
    do: {:reply, {1, "fake glab: #{Enum.join(args, " ")}"}, state}

  defp headers(["--header", header | rest]) do
    [name, value] = String.split(header, ": ", parts: 2)
    Map.put(headers(rest), name, value)
  end

  defp headers([_ | rest]), do: headers(rest)
  defp headers([]), do: %{}

  defp push_branch(state),
    do: %{state | branch: %{state.branch | at: "later", written: DateTime.add(@written, 1)}}

  defp write(path, body, state) do
    {fault, faults} = List.pop_at(state.faults, 0, :ok)
    state = %{state | faults: faults, writes: [{path, body} | state.writes]}

    case fault do
      :refused ->
        {:reply, {1, "glab: 422 Unprocessable (HTTP 422)"}, state}

      :unsent ->
        {:reply, {1, broken(path)}, state}

      :lost ->
        {:reply, {1, broken(path)}, elem(carry_out(path, body, state), 1)}

      :pushed ->
        {answer, state} = carry_out(path, body, push_branch(state))
        {:reply, answer, state}

      {:dies, pid, moment} ->
        state = if moment == :after, do: elem(carry_out(path, body, state), 1), else: state
        ref = Process.monitor(pid)
        Process.exit(pid, :kill)

        receive do
          {:DOWN, ^ref, _, _, _} -> {:reply, {1, ""}, state}
        end

      :ok ->
        {answer, state} = carry_out(path, body, state)
        {:reply, answer, state}
    end
  end

  defp broken(path), do: ~s(Post "https://gitlab.test/api/v4/#{path}": unexpected EOF)

  defp carry_out("mr/discussions", %{"body" => body, "position" => position}, state) do
    {note, state} = note(state, @user, body, position)
    {ok(%{"id" => "d#{note.id}", "notes" => [json(note)]}), state}
  end

  defp carry_out("mr/notes", %{"body" => body}, state) do
    {note, state} = note(state, @user, body, nil)
    {ok(json(note)), state}
  end

  defp carry_out("mr/approve", %{"sha" => sha}, state) do
    cond do
      sha != "head-#{state.head}" ->
        {{1, "glab: 409 SHA does not match HEAD of source branch: x (HTTP 409)"}, state}

      state.approved != nil ->
        {{1, "glab: 401 Unauthorized (HTTP 401)"}, state}

      true ->
        state = say(state, "approved this merge request")
        {ok(%{"iid" => 7}), %{state | approved: sha, standing: nil}}
    end
  end

  # Without `auto_merge` it merges whatever the pipeline is at. A squash the project never
  # allows is dropped without a word.
  defp carry_out("mr/merge", body, state) do
    squash = if is_boolean(body["squash"]), do: body["squash"], else: state.mr["squash_on_merge"]
    squash = squash and state.squash_option != "never"
    state = put_in(state.mr["squash_on_merge"], squash)

    cond do
      state.mr["state"] != "opened" ->
        {{1, "glab: 405 Method Not Allowed (HTTP 405)"}, state}

      state.stated_head and body["sha"] == nil ->
        {{1, "glab: SHA must be provided when merging (HTTP 400)"}, state}

      body["sha"] not in [nil, "head-#{state.head}"] ->
        {{1, "glab: 409 SHA does not match HEAD of source branch: x (HTTP 409)"}, state}

      body["auto_merge"] == true and state.pipeline == :running ->
        state = put_in(state.mr["merge_when_pipeline_succeeds"], true)
        {ok(mr(state)), state}

      true ->
        state = merged(state)
        {ok(mr(state)), state}
    end
  end

  # Nothing to cancel is answered 201, with the refusal in the body.
  defp carry_out("mr/cancel_merge_when_pipeline_succeeds", _body, state) do
    if state.mr["merge_when_pipeline_succeeds"] do
      state = put_in(state.mr["merge_when_pipeline_succeeds"], false)
      {ok(%{"status" => "success"}), state}
    else
      {ok(%{
         "message" => "Can't cancel the automatic merge",
         "status" => "error",
         "http_status" => 406
       }), state}
    end
  end

  defp carry_out("mr/rebase", _body, state),
    do: {ok(%{"rebase_in_progress" => true}), %{state | rebased: state.rebased + 1}}

  defp carry_out("mr", body, state) do
    fields =
      Map.new(body, fn
        {"state_event", event} -> {"state", %{"close" => "closed", "reopen" => "opened"}[event]}
        {"title", title} -> {"title", title}
      end)

    fields =
      if title = fields["title"],
        do: Map.put(fields, "draft", title =~ ~r/^(\[draft\]|\(draft\)|draft:)/i),
        else: fields

    state = update_in(state.mr, &Map.merge(&1, fields))
    {ok(mr(state)), state}
  end

  # GitLab announces the request before it looks for the user among the reviewers, and
  # takes back their approval only after.
  # https://gitlab.com/gitlab-org/gitlab/-/blob/v18.9.0-ee/app/services/merge_requests/update_reviewer_state_service.rb
  defp carry_out("graphql", _body, state) do
    if Version.compare(String.replace(state.version, "-ee", ""), "18.9.0") == :lt do
      {{1, "glab: Field 'mergeRequestRequestChanges' doesn't exist on type 'Mutation'"}, state}
    else
      errors = if state.seat, do: [], else: ["Reviewer not found"]
      state = say(state, "requested changes")

      {ok(%{
         "data" => %{"reviewer" => %{"errors" => []}, "changes" => %{"errors" => errors}}
       }),
       %{
         state
         | changes_requested: state.changes_requested + 1,
           standing: "REQUESTED_CHANGES",
           approved: if(state.seat, do: nil, else: state.approved)
       }}
    end
  end

  # GitLab compares when the branch's commit was written, to the second.
  defp carry_out("projects/" <> _ = path, headers, state) do
    cond do
      state.branch == nil or path != branch_path(state.branch) ->
        {{1, "glab: 404 Branch Not Found (HTTP 404)"}, state}

      not state.branch.mine ->
        {{1, "glab: 403 Forbidden (HTTP 403)"}, state}

      DateTime.after?(state.branch.written, http_date(headers["If-Unmodified-Since"])) ->
        {{1, "glab: 412 Precondition Failed (HTTP 412)"}, state}

      true ->
        {{0, ""}, %{state | branch: nil}}
    end
  end

  @months ~w(Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec)
  defp http_date(text) do
    [_, day, month, year, time] =
      Regex.run(~r/^[A-Z][a-z]{2}, (\d\d) (\w{3}) (\d{4}) (\S{8}) GMT$/, text)

    month = String.pad_leading("#{Enum.find_index(@months, &(&1 == month)) + 1}", 2, "0")
    {:ok, at, 0} = DateTime.from_iso8601("#{year}-#{month}-#{day}T#{time}Z")
    at
  end

  defp merged(state) do
    merged = %{sha: "head-#{state.head}", squash: state.mr["squash_on_merge"]}
    %{state | merged: merged, mr: Map.put(state.mr, "state", "merged")}
  end

  defp note(state, author, body, position) do
    note = %{id: state.next, author: author, body: body, position: position}
    {note, %{state | next: state.next + 1, notes: state.notes ++ [note]}}
  end

  # What GitLab itself writes on the merge request in the user's name.
  defp say(state, body) do
    note = %{id: state.next, author: @user, body: body, position: nil, system: true}
    %{state | next: state.next + 1, said: [note | state.said]}
  end

  defp json(note) do
    position = note.position && Map.put_new(note.position, "new_path", nil)

    %{
      "id" => note.id,
      "body" => note.body,
      "system" => Map.get(note, :system, false),
      "author" => %{"username" => note.author},
      "position" => position
    }
  end

  defp read("user", _body, _rest, _state), do: ok(%{"username" => @user})

  # How far the target moved on is said only when asked.
  defp read("mr?" <> query, _body, _rest, state) do
    counted? = query =~ "include_diverged_commits_count=true"
    ok(if(counted?, do: mr(state), else: Map.delete(mr(state), "diverged_commits_count")))
  end

  defp read("mr", _body, _rest, state), do: ok(Map.delete(mr(state), "diverged_commits_count"))

  defp read("mr/diffs" <> _, _body, _rest, _state) do
    ok([%{"old_path" => "src/cart.ts", "new_path" => "src/cart.ts", "diff" => @diff}])
  end

  defp read("mr/approvals", _body, _rest, state),
    do: ok(%{"user_has_approved" => state.approved != nil})

  defp read("mr/notes?" <> query, _body, _rest, state) do
    %{"page" => page, "per_page" => size} = URI.decode_query(query)
    {page, size} = {String.to_integer(page), String.to_integer(size)}

    (state.notes ++ state.said)
    |> Enum.sort_by(& &1.id, :desc)
    |> Enum.slice((page - 1) * size, size)
    |> Enum.map(&json/1)
    |> ok()
  end

  defp read("projects/1" <> _ = path, _body, _rest, state) do
    if state.branch != nil and path == branch_path(state.branch) do
      # The commit's author wrote it an hour east of Greenwich.
      written =
        state.branch.written
        |> DateTime.add(3600)
        |> Calendar.strftime("%Y-%m-%dT%H:%M:%S.000+01:00")

      ok(%{"commit" => %{"id" => state.branch.at, "authored_date" => written}})
    else
      {1, "glab: 404 Branch Not Found (HTTP 404)"}
    end
  end

  # https://docs.gitlab.com/api/projects/
  defp read("projects/" <> path, _body, _rest, state) do
    cond do
      not String.ends_with?(path, "?license=false") ->
        listing(state)

      state.squash_option ->
        ok(%{"merge_method" => "merge", "squash_option" => state.squash_option})

      true ->
        {1, "glab: 403 Forbidden (HTTP 403)"}
    end
  end

  # A query without variables of its own is in the arguments: what `HalC2.PullRequests.GitLab`
  # reads beside a merge request, or the listing's approvals.
  defp read("graphql", body, rest, state) when body == %{} do
    if Enum.any?(rest, &(&1 =~ "metadata")), do: facts(state), else: approvals(state)
  end

  defp read(path, _body, _rest, _state), do: {1, "glab: 404 Not Found (HTTP 404) #{path}"}

  defp mr(state) do
    head = "head-#{state.head}"

    refs =
      if state.refs,
        do: %{"base_sha" => "base", "start_sha" => "start", "head_sha" => head}

    Map.merge(%{"iid" => 7, "sha" => head, "diff_refs" => refs}, state.mr)
  end

  # The project's listing, and what it asks beside it (`HalC2.PullRequests.Hosts`).
  defp listing(state) do
    ok([
      %{
        "iid" => 7,
        "title" => "Cart totals",
        "web_url" => "https://gitlab.com/acme/shop/-/merge_requests/7",
        "state" => "opened",
        "sha" => "head-#{state.head}",
        "source_branch" => "feature/cart",
        "target_branch" => "main",
        "author" => %{"username" => "mona"},
        "created_at" => "2026-12-01T00:00:00Z",
        "updated_at" => "2026-12-02T00:00:00Z"
      }
    ])
  end

  # https://docs.gitlab.com/api/graphql/reference/#mergerequestpermissions
  defp facts(state) do
    branch = state.branch
    removable? = branch != nil and branch.mine and branch.at == mr(state)["sha"]

    ok(%{
      "data" => %{
        "metadata" => %{"version" => state.version},
        "project" => %{
          "mergeRequest" => %{
            "diffStatsSummary" => %{"additions" => 3, "deletions" => 1},
            "sourceProject" => %{"fullPath" => state.source},
            "userPermissions" => %{"removeSourceBranch" => removable?}
          }
        }
      }
    })
  end

  defp approvals(state) do
    standing = if state.seat, do: state.standing

    row = %{
      "iid" => "7",
      "approved" => true,
      "approvalsRequired" => 0,
      "approvalsLeft" => 0,
      "approvedBy" => %{"nodes" => if(state.approved, do: [%{"username" => @user}], else: [])},
      "reviewers" => %{
        "nodes" => [%{"mergeRequestInteraction" => %{"reviewState" => standing}}]
      }
    }

    ok(%{"data" => %{"project" => %{"mergeRequests" => %{"nodes" => [row]}}}})
  end

  defp ok(answer), do: {0, JSON.encode!(answer)}
end

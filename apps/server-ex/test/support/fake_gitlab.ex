defmodule HalC2.Test.FakeGitLab do
  @moduledoc """
  A GitLab with one merge request that remembers what is posted to it, for tests of a
  review sent in pieces (`HalC2.PullRequests.GitLabReview`). Its `glab` is a small script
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
  "18.9.0-ee"), `:refs` (false: the merge request reports no diff revisions).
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
    * `{:dies, pid, when}` - `pid` is killed `:before` or `:after` GitLab carries it out
  """
  def fail(faults), do: GenServer.call(__MODULE__, {:fail, faults})

  @doc "Pushes a commit: the merge request's head becomes `head-<n>`."
  def push, do: GenServer.call(__MODULE__, :push)

  @doc "Somebody else's remark on the merge request."
  def remark(author, body), do: GenServer.call(__MODULE__, {:remark, author, body})

  @doc """
  What the merge request holds: its `notes` in order (`body`, `line`, `position`,
  `author`), `approved` (the commit the user approved, or nil), `changes_requested` (how
  often they asked for changes), `standing` (their reviewer state now, nil or
  "REQUESTED_CHANGES") and `writes`, each request that asked for a change, in order.
  """
  def state, do: GenServer.call(__MODULE__, :state)

  @impl true
  def init(opts) do
    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}, backlog: 64])

    server = self()
    spawn_link(fn -> accept(listener, server) end)

    {:ok,
     %{
       listener: listener,
       version: opts[:version] || "18.9.0-ee",
       refs: Keyword.get(opts, :refs, true),
       head: 1,
       next: 100,
       notes: [],
       approved: nil,
       changes_requested: 0,
       standing: nil,
       writes: [],
       faults: []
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

  # GitLab keeps an approval through a push unless the project says otherwise.
  def handle_call(:push, _from, state), do: {:reply, :ok, %{state | head: state.head + 1}}

  def handle_call({:remark, author, body}, _from, state),
    do: {:reply, :ok, elem(note(state, author, body, nil), 1)}

  def handle_call(:state, _from, state) do
    held = Map.take(state, [:notes, :approved, :changes_requested, :standing, :writes])
    {:reply, %{held | writes: Enum.reverse(held.writes)}, state}
  end

  def handle_call({:glab, ["api", path | rest], input}, _from, state) do
    body = if input == "", do: %{}, else: JSON.decode!(input)
    path = String.replace(path, ~r/^projects\/[^\/]+\/merge_requests\/\d+/, "mr")

    if "--method" in rest and not reads?(path, body),
      do: write(path, body, state),
      else: {:reply, read(path, body, rest, state), state}
  end

  def handle_call({:glab, args, _input}, _from, state),
    do: {:reply, {1, "fake glab: #{Enum.join(args, " ")}"}, state}

  defp reads?("graphql", %{"query" => query}), do: not String.contains?(query, "mutation")
  defp reads?(_path, _body), do: false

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
        {ok(%{"iid" => 7}), %{state | approved: sha, standing: nil}}
    end
  end

  defp carry_out("graphql", _body, state) do
    if Version.compare(String.replace(state.version, "-ee", ""), "18.9.0") == :lt do
      {{1, "glab: Field 'mergeRequestRequestChanges' doesn't exist on type 'Mutation'"}, state}
    else
      done = %{"errors" => []}

      {ok(%{"data" => %{"reviewer" => done, "changes" => done}}),
       %{
         state
         | changes_requested: state.changes_requested + 1,
           standing: "REQUESTED_CHANGES",
           approved: nil
       }}
    end
  end

  defp note(state, author, body, position) do
    note = %{id: state.next, author: author, body: body, position: position}
    {note, %{state | next: state.next + 1, notes: state.notes ++ [note]}}
  end

  defp json(note) do
    position = note.position && Map.put_new(note.position, "new_path", nil)

    %{
      "id" => note.id,
      "body" => note.body,
      "system" => false,
      "author" => %{"username" => note.author},
      "position" => position
    }
  end

  defp read("user", _body, _rest, _state), do: ok(%{"username" => @user})

  defp read("mr?with_labels_details=true", body, rest, state), do: read("mr", body, rest, state)

  defp read("mr", _body, _rest, state) do
    head = "head-#{state.head}"

    refs =
      if state.refs,
        do: %{"base_sha" => "base", "start_sha" => "start", "head_sha" => head}

    ok(%{"iid" => 7, "state" => "opened", "sha" => head, "diff_refs" => refs})
  end

  defp read("mr/diffs" <> _, _body, _rest, _state) do
    ok([%{"old_path" => "src/cart.ts", "new_path" => "src/cart.ts", "diff" => @diff}])
  end

  defp read("mr/approvals", _body, _rest, state),
    do: ok(%{"user_has_approved" => state.approved != nil})

  defp read("mr/notes?" <> query, _body, _rest, state) do
    %{"page" => page, "per_page" => size} = URI.decode_query(query)
    {page, size} = {String.to_integer(page), String.to_integer(size)}

    state.notes
    |> Enum.reverse()
    |> Enum.slice((page - 1) * size, size)
    |> Enum.map(&json/1)
    |> ok()
  end

  # The project's listing, and what it asks beside it (`HalC2.PullRequests.Hosts`).
  defp read("projects/" <> _, _body, _rest, state) do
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

  # A query without variables of its own is in the arguments: what `HalC2.PullRequests.GitLab`
  # reads beside a merge request, or the listing's approvals.
  defp read("graphql", body, rest, state) when body == %{} do
    if Enum.any?(rest, &(&1 =~ "metadata")), do: facts(state), else: approvals(state)
  end

  defp read("graphql", %{"query" => _}, _rest, state) do
    asked = %{"reviewState" => state.standing || "UNREVIEWED"}
    reviewers = [%{"username" => @user, "mergeRequestInteraction" => asked}]

    ok(%{
      "data" => %{"project" => %{"mergeRequest" => %{"reviewers" => %{"nodes" => reviewers}}}}
    })
  end

  defp read(path, _body, _rest, _state), do: {1, "glab: 404 Not Found (HTTP 404) #{path}"}

  defp facts(state) do
    ok(%{
      "data" => %{
        "metadata" => %{"version" => state.version},
        "project" => %{
          "mergeRequest" => %{"diffStatsSummary" => %{"additions" => 3, "deletions" => 1}}
        }
      }
    })
  end

  defp approvals(state) do
    row = %{
      "iid" => "7",
      "approved" => true,
      "approvalsRequired" => 0,
      "approvalsLeft" => 0,
      "approvedBy" => %{"nodes" => if(state.approved, do: [%{"username" => @user}], else: [])},
      "reviewers" => %{
        "nodes" => [%{"mergeRequestInteraction" => %{"reviewState" => state.standing}}]
      }
    }

    ok(%{"data" => %{"project" => %{"mergeRequests" => %{"nodes" => [row]}}}})
  end

  defp ok(answer), do: {0, JSON.encode!(answer)}
end

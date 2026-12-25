defmodule HalC2.PullRequests.Branches do
  @moduledoc """
  The one answer to "which pull request is this branch's?" on GitHub
  (`HalC2.PullRequests.GitHub.branch_pull_request/2`), for every reader that asks it: a
  checkout's branch status (`HalC2.Vcs`), thread pull request discovery
  (`HalC2.PullRequests.Discovery`) and storage cleanup. Keys are `{cwd, branch}`.

  An answer is believed for a minute while its pull request is open and five otherwise.
  A failure is answered again until its wait passes: 20 seconds, doubling with each
  failure in a row up to 15 minutes, and kept past its wait for a long quiet so the
  next one waits longer. `fresh: true` asks past a believed answer, not past a failure's
  wait; `fresh: :hand`, for a refresh the user asked for, past a failure's wait too,
  unless a Forgejo server said to slow down (GitHub's own limit is waited out in
  `HalC2.GitHub.Limits`, under every read, until the reset GitHub gives). One that
  fails again inside the wait leaves the wait as it was, except that a Forgejo server's
  rate limit is waited out in full from that answer. `fresh: time` (`now/0`) only past
  one read before `time`, so readers checking the same thing since `time` share one
  read. Readers asking for the same branch while it is being read get that read's answer
  rather than asking again.

  A repository's open pull requests (`open_pull_requests/4`) are held the same way, keyed
  by host and repository, so every branch and commit of it is matched from one read:
  believed for 30 seconds, under the minute discovery sweeps at, so each sweep reads
  it once. A change made through the MC forgets them too. A Forgejo repository's pull
  requests (`repository_pull_requests/3`), which Forgejo cannot list by branch, are held
  the same way, keyed by the server's API and the login read as, so its branches are all
  matched from one read (upstream #36387). Which server and login a checkout's remote
  is read as (`repository_reader/3`) is held beside it, so a held list is answered
  without looking the login up.

  The last pull request found for a branch, by its own read or matched from the open list
  for a reader that names the branch's head (`identity:`), is kept apart (`last_known/3`)
  past every wait and every forget, for a reader to show while the host cannot be
  reached. It goes only when it stops being true: a read that finds another pull request
  or none replaces it, and removing the checkout drops it (`drop_checkout/1`). The
  newest 256 are kept, so checkouts that vanish another way do not pile up.

  A change made through the MC, or a hand refresh, forgets what is held (`forget/0,1`, or
  of one pull request with `forget_pull_request/2`) so it is asked again, and a read that
  was under way then answers its callers but is not kept. A call made for something the
  user asked (`HalC2.GitHub.asked/1`) is never held nor shared. A Forgejo server's rate
  limit stays held through a forget as well. With the service down,
  every read asks the host. Times come from `:github_clock` (milliseconds), as in
  `HalC2.GitHub`.
  """

  use GenServer

  alias HalC2.PullRequests.GitHub

  @open_ttl 60_000
  @quiet_ttl 5 * 60_000
  @failure_ttl 20_000
  @failure_max_ttl 15 * 60_000
  @open_pulls_ttl 30_000
  @known_max 256

  @doc """
  Options: `fetch`, `(cwd, branch) -> {:ok, pull request | nil} | {:error, reason}`, and
  `fetch_open`, `(cwd, host, repository) -> {:ok, %{pulls, complete}} | {:error, reason}`,
  and `fetch_list`, `(cwd, remote, deadline) -> {:ok, %{pulls, complete}} | {:error, reason}`,
  and `resolve`, `(cwd, remote) -> {:ok, remote} | {:error, reason}`.
  """
  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc """
  The branch's pull request: `{:ok, pull request | nil}` or `{:error, reason}`, as
  `HalC2.PullRequests.GitHub.branch_pull_request/2` gives it. Option `fresh: true`.
  """
  def pull_request(cwd, branch, opts \\ []), do: cwd |> lookup(branch, opts) |> elem(0)

  @doc """
  As `pull_request/3`, with whether the answer was read for this call (or a read under
  way it joined) rather than held: `{answer, read?}`.
  """
  def lookup(cwd, branch, opts \\ []) do
    if GenServer.whereis(__MODULE__) && not HalC2.GitHub.asked?() do
      cwd = canonical(cwd)
      call({cwd, branch}, opts, cwd)
    else
      {GitHub.branch_pull_request(cwd, branch), true}
    end
  end

  @doc """
  The open pull requests of `repository` on `host`, read from checkout `cwd` when nothing
  is believed of them, as `HalC2.PullRequests.GitHub.open_pull_requests/3` gives them:
  `{{:ok, %{pulls, complete}} | {:error, reason}, read?}`. Option `fresh: true`.
  """
  def open_pull_requests(cwd, host, repository, opts \\ []) do
    key = {:open, String.downcase(host), String.downcase(repository)}

    if GenServer.whereis(__MODULE__) && not HalC2.GitHub.asked?() do
      call(key, opts, cwd)
    else
      {GitHub.open_pull_requests(cwd, host, repository), true}
    end
  end

  @doc """
  The pull requests of Forgejo `remote` (`HalC2.PullRequests.parse_remote/1`, with the
  remote's `:url`, its server's `:api` and the `:login` it is read as), read from
  checkout `cwd` when nothing is believed of them, as
  `HalC2.SourceControl.ChangeRequests.forgejo_pulls/3` gives them:
  `{{:ok, %{pulls, complete}} | {:error, reason}, read?}`; a held failure answers
  `read?` false. Options `fresh:` and `deadline:`, which a read this call starts stops at.
  """
  def repository_pull_requests(cwd, remote, opts \\ []) do
    key = {:list, {remote.api, remote.login}, String.downcase(remote.repository)}

    if GenServer.whereis(__MODULE__) && not HalC2.GitHub.asked?() do
      GenServer.call(
        __MODULE__,
        {:lookup, key, fresh(opts), {cwd, remote, opts[:deadline]}},
        :infinity
      )
    else
      {HalC2.SourceControl.ChangeRequests.forgejo_pulls(cwd, remote, opts[:deadline]), true}
    end
  end

  @doc """
  What checkout `cwd`'s Forgejo `remote` (with its `:url`) is read as: the remote with
  its server's `:api` and `:login`, for `repository_pull_requests/3`, as
  `HalC2.SourceControl.ChangeRequests.forgejo_reader/2` resolves it, or its error:
  `{{:ok, remote} | {:error, reason}, read?}`. Held as the list is, keyed by checkout,
  remote URL and repository, so a held list costs no login lookup (`tea login list`, fj's
  `whoami`): believed for 30 seconds, a failure held as a list's failure is, and
  forgotten with the lists. Options `fresh:`.
  """
  def repository_reader(cwd, remote, opts \\ []) do
    key = {:reader, cwd && canonical(cwd), {remote[:url], String.downcase(remote.repository)}}

    if GenServer.whereis(__MODULE__) && not HalC2.GitHub.asked?() do
      call(key, opts, {cwd, remote})
    else
      {HalC2.SourceControl.ChangeRequests.forgejo_reader(cwd, remote), true}
    end
  end

  @doc """
  The most recently updated open pull request in `pulls` whose head is `branch` of the
  repository itself; a fork's branch of the same name is someone else's.
  """
  def open_pull(pulls, branch),
    do: Enum.find(pulls, &(&1["headRef"] == branch and &1["crossRepository"] != true))

  @doc """
  As `lookup/3`, matching `branch` from the repository's pooled open pull requests
  (`open_pull_requests/4`) first and falling back to `lookup/3` only when `branch` has
  no open pull request.

  With `fresh:` set, asks the branch alone rather than re-reading the repository's whole
  open list. Option `open_cwd:` lets the pooled read run from a different checkout (such
  as the project root) than the branch's own look-up.

  Option `on_read:` is called with the whole open list when this call is the one that
  read it, so a reader that acts on every pull request a read lists (rather than on the
  branch's alone) does so once per read however many branches are polling. The match
  then answers `read?` false: the caller's work on it is done.

  Option `identity:` (the branch's `"headIdentity"`, as `HalC2.PullRequests.Head` gives
  it) keeps a match from the open list for `last_known/3`, as the branch's own read is.
  """
  def lookup_pooled(cwd, host, repository, branch, opts \\ []) do
    if opts[:fresh] in [nil, false] do
      open_cwd = Keyword.get(opts, :open_cwd, cwd)

      case open_pull_requests(open_cwd, host, repository, opts) do
        {{:ok, %{pulls: pulls}}, read?} when is_list(pulls) ->
          on_read = opts[:on_read]
          if read? and on_read, do: on_read.(pulls)

          case open_pull(pulls, branch) do
            %{} = pr ->
              if Keyword.has_key?(opts, :identity), do: remember(cwd, branch, pr, opts[:identity])
              {{:ok, pr}, read? and on_read == nil}

            nil ->
              lookup(cwd, branch, opts)
          end

        {error, read?} ->
          {error, read?}
      end
    else
      lookup(cwd, branch, opts)
    end
  end

  @doc """
  The pull request the branch's last successful read found, while its head is still
  `identity` (its `"headIdentity"`, as `HalC2.PullRequests.Head` gives it), or nil.
  """
  def last_known(cwd, branch, identity) do
    with true <- GenServer.whereis(__MODULE__) != nil,
         %{"headIdentity" => ^identity} = pr <-
           GenServer.call(__MODULE__, {:known, {canonical(cwd), branch}}) do
      pr
    else
      _ -> nil
    end
  end

  @doc """
  What a branch's status shows of a host's answer for the branch's head `identity`
  (`HalC2.SourceControl.ChangeRequests.for_branch/4`): `:unknown` shows the change
  request last found for that head (`last_known/3`, as it was kept), anything else is
  kept as the last found, nil dropping what was, and shown. Without an identity nothing
  is kept, and an unknown shows none.
  """
  def settle(_cwd, _branch, :unknown, nil), do: nil
  def settle(cwd, branch, :unknown, identity), do: last_known(cwd, branch, identity)
  def settle(_cwd, _branch, answer, nil), do: answer

  def settle(cwd, branch, answer, identity) do
    remember(cwd, branch, answer, identity)
    answer
  end

  defp remember(cwd, branch, pr, identity) do
    if GenServer.whereis(__MODULE__) && not HalC2.GitHub.asked?() do
      pr = pr && Map.put(pr, "headIdentity", identity)
      GenServer.call(__MODULE__, {:remember, {canonical(cwd), branch}, pr})
    end
  end

  @doc "Now, in the milliseconds of `:github_clock`, for `fresh: time`."
  def now, do: (Application.get_env(:hal_c2, :github_clock) || (&system_ms/0)).()

  defp fresh(opts) do
    case opts[:fresh] do
      time when is_integer(time) -> time
      :hand -> :hand
      fresh -> fresh == true
    end
  end

  # Says whether the caller is a sweep: the read runs in a process of its own.
  defp call(key, opts, cwd) do
    background? = HalC2.CommandTurns.background?()
    GenServer.call(__MODULE__, {:lookup, key, fresh(opts), cwd, background?}, :infinity)
  end

  @doc """
  Forgets what is held of the branches of checkout `cwd`, or of every one, so they are
  asked again. The last pull request found (`last_known/3`) stays.
  """
  def forget(cwd \\ nil) do
    if GenServer.whereis(__MODULE__),
      do: GenServer.call(__MODULE__, {:forget, cwd && canonical(cwd)})

    :ok
  end

  @doc """
  Forgets the branches held as having pull request `number` of `repository` on any host,
  and drops every read under way, whose answer could be that pull request.
  """
  def forget_pull_request(repository, number) do
    if GenServer.whereis(__MODULE__),
      do: GenServer.call(__MODULE__, {:forget_pull_request, repository, number})

    :ok
  end

  @doc """
  As `forget/1` for removed checkout `cwd`, and drops the last pull requests found. The
  repositories' open lists stand: removing a checkout changes nothing on the host.

  Every checkout path is made canonical (`HalC2.Paths.canonical/1`) by the calling process
  before it reaches this one, so a trailing slash, a symlink or `..` still names the
  checkout and the process only compares strings: the walk is an `lstat` per path
  component, which does not belong in the process every look-up goes through.
  """
  def drop_checkout(cwd) do
    if GenServer.whereis(__MODULE__),
      do: GenServer.call(__MODULE__, {:drop_checkout, canonical(cwd)})

    :ok
  end

  defp canonical(path), do: HalC2.Paths.canonical(path) || Path.expand(path)

  @impl true
  def init(opts) do
    {:ok,
     %{
       fetch: Keyword.get(opts, :fetch, &GitHub.branch_pull_request/2),
       fetch_open: Keyword.get(opts, :fetch_open, &GitHub.open_pull_requests/3),
       fetch_list:
         Keyword.get(opts, :fetch_list, &HalC2.SourceControl.ChangeRequests.forgejo_pulls/3),
       resolve: Keyword.get(opts, :resolve, &HalC2.SourceControl.ChangeRequests.forgejo_reader/2),
       entries: %{},
       known: %{},
       known_max: Keyword.get(opts, :known_max, @known_max),
       reading: %{},
       readers: %{},
       started: %{},
       background: []
     }}
  end

  @impl true
  def handle_call({:lookup, {cwd, _branch} = key, fresh?}, from, state),
    do: handle_call({:lookup, key, fresh?, cwd}, from, state)

  # As an MC from before background lookups were told apart asks.
  def handle_call({:lookup, key, fresh, cwd}, from, state),
    do: handle_call({:lookup, key, fresh, cwd, false}, from, state)

  def handle_call({:lookup, key, fresh, cwd, background?}, from, state) do
    now = now()
    entry = state.entries[key]

    cond do
      entry && entry.expires > now &&
          ((fresh != :hand and match?({:error, _}, entry.answer)) or held?(entry, fresh)) ->
        {:reply, {entry.answer, false}, state}

      entry && slowed?(state.entries, {key, entry}, now) ->
        {:reply, {entry.answer, false}, state}

      (ref = state.reading[key]) && joins?(state.started[ref], fresh) &&
          (background? or ref not in background(state)) ->
        {:noreply, update_in(state.readers[ref], &[from | &1])}

      # A read under way that began before `fresh`, or that waits its turn behind what
      # people asked for while a person asks, is left to answer its own callers: this one
      # starts after it, and is the one kept.
      true ->
        read = reader(state, key, cwd)
        run = fn -> safely(read) end
        run = if background?, do: fn -> HalC2.CommandTurns.background(run) end, else: run
        %Task{ref: ref} = Task.async(run)
        behind = background(state)

        {:noreply,
         %{
           state
           | reading: Map.put(state.reading, key, ref),
             readers: Map.put(state.readers, ref, [from]),
             started: Map.put(state.started, ref, now)
         }
         |> Map.put(:background, if(background?, do: [ref | behind], else: behind))}
    end
  end

  def handle_call({:known, key}, _from, state) do
    {_seq, pr} = state.known[key] || {nil, nil}
    {:reply, pr, state}
  end

  def handle_call({:remember, key, pr}, _from, state),
    do: {:reply, :ok, %{state | known: known(state, key, {:ok, pr})}}

  def handle_call({:drop_checkout, cwd}, _from, state) do
    dropped? = fn
      {{_kind, _, _}, _} -> false
      {{key_cwd, _}, _} -> key_cwd == cwd
    end

    {:reply, :ok,
     %{
       state
       | entries: Map.reject(state.entries, dropped?),
         reading: Map.reject(state.reading, dropped?),
         known: Map.reject(state.known, dropped?)
     }}
  end

  def handle_call({:forget, cwd}, _from, state) do
    # A change to any checkout can change its repository's open pull requests.
    keep = fn
      {{_kind, _, _}, _} -> false
      {{key_cwd, _}, _} -> cwd != nil and key_cwd != cwd
    end

    now = now()
    kept? = &(keep.(&1) or slowed?(state.entries, &1, now))

    {:reply, :ok,
     %{
       state
       | entries: state.entries |> Enum.filter(kept?) |> Map.new(),
         reading: state.reading |> Enum.filter(keep) |> Map.new()
     }}
  end

  # Matched on the URL's path alone: a remote's host (`ssh.github.com`) need not be the
  # one in gh's URL, and a held answer from another host's same path is only forgotten
  # too soon.
  def handle_call({:forget_pull_request, repository, number}, _from, state) do
    path = String.downcase("/#{repository}/pull/#{number}")

    names? = fn url -> is_binary(url) and String.downcase(URI.parse(url).path || "") == path end

    held? = fn
      {{_kind, _, _}, _} -> true
      {_, %{answer: {:ok, %{"url" => url}}}} -> names?.(url)
      _ -> false
    end

    now = now()
    forgotten? = &(held?.(&1) and not slowed?(state.entries, &1, now))

    {:reply, :ok,
     %{
       state
       | entries: Map.reject(state.entries, forgotten?),
         reading: %{}
     }}
  end

  @impl true
  def handle_info({ref, answer}, %{readers: readers} = state) when is_map_key(readers, ref) do
    Process.demonitor(ref, [:flush])
    now = now()
    {readers, state} = pop_in(state.readers[ref])
    {started, state} = pop_in(state.started[ref])
    state = Map.put(state, :background, List.delete(background(state), ref))
    Enum.each(readers, &GenServer.reply(&1, {answer, true}))

    case Enum.find(state.reading, fn {_, reading} -> reading == ref end) do
      {key, _} ->
        entries = prune(state.entries, now)
        # Read as of when it began: a change made while it ran may be missing from it.
        entry = %{entry(key, answer, entries[key], started, now) | read: started}

        {:noreply,
         %{
           state
           | reading: Map.delete(state.reading, key),
             entries: Map.put(entries, key, entry),
             known: known(state, key, answer)
         }}

      nil ->
        {:noreply, state}
    end
  end

  def handle_info(_other, state), do: {:noreply, state}

  # A branch's own read keeps what it found; a failure keeps what was found before. Kept
  # as `{seq, pr}`, and past `known_max` the oldest goes: a checkout deleted on disk
  # or with its project, rather than through `drop_checkout/1`, is otherwise never asked
  # about again. A cap rather than a look at the disk keeps file reads out of this process.
  defp known(%{known: known}, {_kind, _, _}, _answer), do: known

  defp known(%{known: known, known_max: max}, key, {:ok, %{} = pr}) do
    known = Map.put(known, key, {System.unique_integer([:monotonic]), pr})

    if map_size(known) > max,
      do: Map.delete(known, known |> Enum.min_by(fn {_, {seq, _}} -> seq end) |> elem(0)),
      else: known
  end

  defp known(%{known: known}, key, {:ok, _}), do: Map.delete(known, key)
  defp known(%{known: known}, _key, _error), do: known

  # The reads under way that only the MC's own sweeps asked for. A state from before
  # they were told apart has none.
  defp background(state), do: Map.get(state, :background, [])

  # Whether a reader asking past what was read before `fresh` can share a read that began
  # at `started`.
  defp joins?(started, fresh) when is_integer(fresh), do: started >= fresh
  defp joins?(_started, _fresh), do: true

  defp held?(_entry, false), do: true
  defp held?(_entry, fresh) when fresh in [true, :hand], do: false
  defp held?(entry, since), do: entry.read >= since

  # What reads `key` from checkout `cwd`. GitHub's names are not case sensitive, so the
  # key's lowercased repository reads the same one.
  defp reader(%{fetch_open: fetch}, {:open, host, repository}, cwd),
    do: fn -> fetch.(cwd, host, repository) end

  defp reader(%{fetch_list: fetch}, {:list, _, _}, {cwd, remote, deadline}),
    do: fn -> fetch.(cwd, remote, deadline) end

  defp reader(%{resolve: resolve}, {:reader, _, _}, {cwd, remote}),
    do: fn -> resolve.(cwd, remote) end

  defp reader(%{fetch: fetch}, {_cwd, branch}, cwd), do: fn -> fetch.(cwd, branch) end

  defp safely(read) do
    read.()
  catch
    kind, reason -> {:error, {:failed, Exception.format_banner(kind, reason)}}
  end

  defp entry(_key, {:ok, found}, _before, _started, now) do
    ttl =
      cond do
        match?(%{pulls: _}, found) or match?(%{api: _}, found) -> @open_pulls_ttl
        match?(%{"state" => "open"}, found) -> @open_ttl
        true -> @quiet_ttl
      end

    %{answer: {:ok, found}, failures: 0, read: now, expires: now + ttl}
  end

  # A read begun inside the last failure's wait is a hand refresh: pressing it while the
  # host is down leaves the automatic reads due when they were, at once if that has passed
  # by now. A Forgejo server that answers it with a rate limit is still left alone for a
  # full wait from that answer.
  defp entry(key, error, before, started, now) do
    case before do
      %{failures: failures, expires: expires} when failures > 0 and expires > started ->
        expires = if forgejo_limit?(key, error), do: now + failure_wait(failures), else: expires
        %{answer: error, failures: failures, read: now, expires: expires}

      _ ->
        failures = ((before || %{})[:failures] || 0) + 1
        %{answer: error, failures: failures, read: now, expires: now + failure_wait(failures)}
    end
  end

  defp failure_wait(failures),
    do: min(@failure_ttl * Integer.pow(2, failures - 1), @failure_max_ttl)

  defp forgejo_limit?({kind, _, _}, {:error, {:rate_limited, _}}), do: kind in [:list, :reader]
  defp forgejo_limit?(_key, _answer), do: false

  # Whether a Forgejo server's rate limit is being waited out by this entry: nothing below
  # this process holds its requests back, so neither a hand refresh nor a forget may ask it
  # sooner. Who a remote is read as waits with its list, since looking the login up asks the
  # server too (`fj whoami`).
  defp slowed?(entries, {{:reader, _, _}, %{answer: {:ok, remote}}}, now) do
    list = {:list, {remote.api, remote.login}, String.downcase(remote.repository)}
    is_map_key(entries, list) and slowed?(entries, {list, entries[list]}, now)
  end

  defp slowed?(_entries, {key, entry}, now),
    do: entry.expires > now and forgejo_limit?(key, entry.answer)

  # A failure is kept past its wait, so the next one waits longer, until a long quiet.
  defp prune(entries, now) do
    Map.reject(entries, fn {_, e} = held ->
      e.expires + if(match?({:error, _}, e.answer), do: @failure_max_ttl, else: 0) <= now and
        not slowed?(entries, held, now)
    end)
  end

  defp system_ms, do: System.system_time(:millisecond)
end

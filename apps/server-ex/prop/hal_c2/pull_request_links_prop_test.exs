defmodule HalC2.PullRequestLinksPropTest do
  @moduledoc """
  A state machine over one thread's pull request links
  (`features/mc/orchestration/pull-request-links.feature`): links made by the user, an
  agent and a pull request the thread created (`thread.pull-request.link`), unlinks, the
  links the MC makes when it finds a pull request the thread opened
  (`HalC2.PullRequests.Opened.link/3`, from the turn writer and discovery, and the same
  link sent on a stale read of the thread), a finished task's child handing a link over
  (`HalC2.Orchestration.Delegation`: the caller's automatic link, the child's tombstone),
  the caller's link rolled back when the child turned busy before its unlink (no
  tombstone, and only while the link is the one the handover wrote), and a restart of
  the streams.

  The model keeps each pull request as shown with the source it was linked by, as a
  tombstone, or absent. A link of one already there changes nothing; unlinking one
  the thread created leaves a tombstone, which only the user or an agent bring back;
  the MC never links one the thread carries, tombstones included, and a link handed
  over always leaves a tombstone. A link says whether it wrote one; a rollback drops a
  shown link outright, but never a tombstone or a link written since, and an unlink says
  it was linked only when it unlinked a shown one. After every command
  the test compares the thread's links with the model and checks that a command the
  model says changes nothing appended no event.

  The model also keeps the state of each link's last read (`thread.pull-request-link.sync`
  from `HalC2.PullRequests.Sync`): a read of a link the thread carries, tombstones
  included, records its state, except that a merged pull request stays merged, since a
  read that says otherwise started before the merge. A tombstone keeps its read; a link
  dropped outright loses it, and one brought back from its tombstone starts unread. An
  answer to a read of an earlier link to the pull request records nothing, and links none
  of the stack layers it lists (hal-c2#3225). The test names that earlier link by the
  `linkedAt` it really had, however it was made and however it went.

  An agent links several pull requests in one call (`thread.pull-requests.link`, repeats
  included) and unlinks every one last read in the states it names
  (`thread.pull-requests.unlink`): each is linked or unlinked as one alone is, one never
  read is in no state, the answer names what changed and what was already there, and all
  of it is a single event of the stream.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.Orchestration
  alias HalC2.Projection.PullRequests, as: Links
  alias HalC2.StreamState

  @moduletag timeout: :infinity

  @thread "t1"
  @numbers [1, 2, 3]
  @sources ~w(manual agent created)
  @states ~w(open closed merged)

  property "a thread's pull request links follow the model, tombstones included",
    numtests: HalC2.Prop.numtests(100),
    max_size: 40 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            home = HalC2.Prop.scratch_home("pull-request-links")

            HalC2.Prop.start_services([
              {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
              HalC2.Streams
            ])

            {:ok, _} =
              Orchestration.dispatch(%{
                "type" => "thread.create",
                "threadId" => @thread,
                "projectId" => "project-1",
                "title" => "Links",
                "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"},
                "branch" => "feature/x"
              })

            Process.delete(:earlier)
            {history, state, result} = run_commands(__MODULE__, cmds)
            HalC2.Prop.stop_services()

            (result == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  # --- model ----------------------------------------------------------------------

  # number -> {:shown, source} | :tombstone; absent numbers are not linked.
  # {:snapshot, number} -> the state the link's last read said; absent when unread.
  def initial_state, do: %{}

  def command(_links) do
    n = oneof(@numbers)

    frequency([
      {4, {:call, __MODULE__, :link, [n, oneof(@sources)]}},
      {3, {:call, __MODULE__, :unlink, [n]}},
      {4, {:call, __MODULE__, :found, [n]}},
      {2, {:call, __MODULE__, :found_late, [n]}},
      {2, {:call, __MODULE__, :handed_in, [n, oneof(@sources)]}},
      {2, {:call, __MODULE__, :hand_over, [n]}},
      {2, {:call, __MODULE__, :roll_back, [n, boolean()]}},
      {4, {:call, __MODULE__, :sync, [n, oneof(@states), boolean()]}},
      {2, {:call, __MODULE__, :layer, [n, oneof(@numbers), boolean()]}},
      {3, {:call, __MODULE__, :link_several, [non_empty(list(n))]}},
      {3, {:call, __MODULE__, :unlink_in, [non_empty(list(oneof(@states)))]}},
      {1, {:call, __MODULE__, :restart, []}}
    ])
  end

  def precondition(_links, _call), do: true

  def next_state(links, _result, {:call, _, :link, [n, source]}) do
    case links[n] do
      nil -> Map.put(links, n, {:shown, source})
      :tombstone -> links |> Map.delete({:snapshot, n}) |> Map.put(n, {:shown, source})
      {:shown, _} -> links
    end
  end

  def next_state(links, _result, {:call, _, :unlink, [n]}) do
    case links[n] do
      {:shown, source} when source in ~w(created stack) -> Map.put(links, n, :tombstone)
      {:shown, _} -> Map.drop(links, [n, {:snapshot, n}])
      _ -> links
    end
  end

  def next_state(links, _result, {:call, _, fun, [n]}) when fun in [:found, :found_late],
    do: Map.put_new(links, n, {:shown, "created"})

  def next_state(links, _result, {:call, _, :handed_in, [n, source]}),
    do: Map.put_new(links, n, {:shown, source})

  def next_state(links, _result, {:call, _, :hand_over, [n]}) do
    case links[n] do
      {:shown, _} -> Map.put(links, n, :tombstone)
      _ -> links
    end
  end

  # `current?`: the rollback names the link's linkedAt as it is now, else an older one.
  def next_state(links, _result, {:call, _, :roll_back, [n, current?]}) do
    case links[n] do
      {:shown, _} when current? -> Map.drop(links, [n, {:snapshot, n}])
      _ -> links
    end
  end

  # `current?`: the read was of the link as it is now, else of an earlier one.
  def next_state(links, _result, {:call, _, :sync, [n, state, current?]}) do
    cond do
      links[n] == nil or not current? -> links
      links[{:snapshot, n}] == "merged" and state != "merged" -> links
      true -> Map.put(links, {:snapshot, n}, state)
    end
  end

  # The read of `of` lists `n` as another layer of its stack.
  def next_state(links, _result, {:call, _, :layer, [n, of, current?]}) do
    if current? and match?({:shown, _}, links[of]),
      do: Map.put_new(links, n, {:shown, "stack"}),
      else: links
  end

  def next_state(links, _result, {:call, _, :link_several, [numbers]}),
    do:
      Enum.reduce(numbers, links, &next_state(&2, nil, {:call, __MODULE__, :link, [&1, "agent"]}))

  def next_state(links, _result, {:call, _, :unlink_in, [states]}) do
    links
    |> last_read_in(states)
    |> Enum.reduce(links, &next_state(&2, nil, {:call, __MODULE__, :unlink, [&1]}))
  end

  def next_state(links, _result, {:call, _, :restart, []}), do: links

  # The shown links last read in one of `states`.
  defp last_read_in(links, states) do
    for n <- @numbers, match?({:shown, _}, links[n]), links[{:snapshot, n}] in states, do: n
  end

  defp shown(links), do: for(n <- @numbers, match?({:shown, _}, links[n]), do: n)

  def postcondition(before, call, {reply, seq_before, seq_after, actual}) do
    expected = next_state(before, nil, call)
    unchanged? = expected == before and not match?({:call, _, :restart, _}, call)

    match?({:ok, _}, reply) and actual == expected and
      (not unchanged? or seq_after == seq_before) and
      linked_reply?(call, reply, not unchanged?) and
      several_reply?(before, call, reply, seq_after - seq_before)
  end

  # A call for several names what it changed and what it found so, in one event or none.
  defp several_reply?(before, {:call, _, :link_several, [numbers]}, {:ok, reply}, events) do
    {already, linked} = numbers |> Enum.uniq() |> Enum.split_with(&(&1 in shown(before)))

    Enum.map(reply["linked"], & &1["number"]) == linked and
      Enum.map(reply["alreadyLinked"], & &1["number"]) == already and
      events == min(length(linked), 1)
  end

  defp several_reply?(before, {:call, _, :unlink_in, [states]}, {:ok, reply}, events) do
    unlinked = last_read_in(before, states)

    Enum.sort(for l <- reply["unlinked"], do: {l["number"], l["state"]}) ==
      for(n <- unlinked, do: {n, before[{:snapshot, n}]}) and
      reply["remaining"] == length(shown(before)) - length(unlinked) and
      events == min(length(unlinked), 1)
  end

  defp several_reply?(_before, _call, _reply, _events), do: true

  # A link's reply says whether it wrote one, and when, which a handover rolls back by.
  defp linked_reply?({:call, _, fun, _}, {:ok, reply}, changed?)
       when fun in [:link, :found_late, :handed_in, :layer],
       do: reply["linked"] == changed? and (not changed? or is_binary(reply["linkedAt"]))

  # An unlink says it unlinked only what was shown: never a tombstone or an absent link.
  defp linked_reply?({:call, _, :unlink, _}, {:ok, reply}, changed?),
    do: reply["wasLinked"] == changed?

  defp linked_reply?(_call, _reply, _changed?), do: true

  # --- the real side ----------------------------------------------------------------

  def link(n, source) do
    observe(fn ->
      Orchestration.dispatch(
        Map.merge(key(n), %{
          "type" => "thread.pull-request.link",
          "url" => url(n),
          "source" => source
        })
      )
    end)
  end

  def unlink(n),
    do:
      observe(fn ->
        Orchestration.dispatch(Map.put(key(n), "type", "thread.pull-request.unlink"))
      end)

  def link_several(numbers) do
    observe(fn ->
      Orchestration.dispatch(%{
        "type" => "thread.pull-requests.link",
        "threadId" => @thread,
        "links" => for(n <- numbers, do: n |> key() |> Map.put("url", url(n)))
      })
    end)
  end

  def unlink_in(states) do
    observe(fn ->
      Orchestration.dispatch(%{
        "type" => "thread.pull-requests.unlink",
        "threadId" => @thread,
        "states" => states
      })
    end)
  end

  def found(n), do: observe(fn -> {HalC2.PullRequests.Opened.link(@thread, [url(n)]), :ok} end)

  # The MC's link sent on a stale read, which missed what the thread carries now.
  def found_late(n) do
    observe(fn ->
      Orchestration.dispatch(
        Map.merge(key(n), %{
          "type" => "thread.pull-request.link",
          "url" => url(n),
          "source" => "created",
          "automatic" => true
        })
      )
    end)
  end

  # A link a finished task's child hands its caller, with what the child heard of it.
  def handed_in(n, source) do
    observe(fn ->
      Orchestration.dispatch(
        Map.merge(key(n), %{
          "type" => "thread.pull-request.link",
          "url" => url(n),
          "source" => source,
          "automatic" => true,
          "heard" => %{"state" => "open", "checksFailed" => false}
        })
      )
    end)
  end

  def hand_over(n) do
    observe(fn ->
      Orchestration.dispatch(
        Map.merge(key(n), %{"type" => "thread.pull-request.unlink", "tombstone" => true})
      )
    end)
  end

  # What `Delegation.hand_over/3` sends the caller when the child turned busy.
  def roll_back(n, current?) do
    observe(fn ->
      Orchestration.dispatch(
        Map.merge(key(n), %{
          "type" => "thread.pull-request.unlink",
          "tombstone" => false,
          "expectedLinkedAt" => linked_at(n, current?)
        })
      )
    end)
  end

  # When the link to `n` was made, or the one before it (`gone/2`).
  defp linked_at(n, true),
    do: Enum.find_value(thread_links(), &(&1["number"] == n && &1["linkedAt"]))

  defp linked_at(n, false),
    do: Map.get(Process.get(:earlier, %{}), n, "1970-01-01T00:00:00.000Z")

  # A stack layer, as `HalC2.PullRequests.Sync` links it for the link whose read listed it.
  def layer(n, of, current?) do
    observe(fn ->
      Orchestration.dispatch(
        Map.merge(key(n), %{
          "type" => "thread.pull-request.link",
          "url" => url(n),
          "source" => "stack",
          "layerOf" =>
            of |> key() |> Map.delete("threadId") |> Map.put("linkedAt", linked_at(of, current?))
        })
      )
    end)
  end

  # A host read of the link, as `HalC2.PullRequests.Sync` records it.
  def sync(n, state, current?) do
    observe(fn ->
      Orchestration.dispatch(
        Map.merge(key(n), %{
          "type" => "thread.pull-request-link.sync",
          "expectedLinkedAt" => linked_at(n, current?),
          "snapshot" => %{"state" => state},
          "stack" => nil
        })
      )
    end)
  end

  def restart do
    observe(fn ->
      HalC2.Prop.restart_service(HalC2.Streams)
      {:ok, %{}}
    end)
  end

  # `{reply, seq before, seq after, links as the model keeps them}`.
  defp observe(fun) do
    before = seq()
    was = thread_links()
    later_than(was)
    reply = fun.()
    Process.put(:earlier, Map.merge(Process.get(:earlier, %{}), gone(was, thread_links())))
    {reply, before, seq(), links()}
  end

  # When each link of `was` that is not in `now` any more was made, by number: it was
  # dropped, or its tombstone was brought back as a new link.
  defp gone(was, now) do
    for link <- was,
        kept = Enum.find(now, &(&1["number"] == link["number"])),
        kept == nil or (tombstone?(link) and not tombstone?(kept)),
        into: %{},
        do: {link["number"], link["linkedAt"]}
  end

  defp tombstone?(link), do: link["source"] == "stack-dismissed"

  # A link's `linkedAt` is in milliseconds: the next one is made in a later one, as a link
  # removed and added back while a host reads it is.
  defp later_than(links) do
    if Enum.any?(links, &(&1["linkedAt"] >= HalC2.Orchestration.Entities.now())),
      do: later_than(links)
  end

  defp seq, do: HalC2.Streams.state(@thread).seq

  defp thread_links,
    do: Links.of(StreamState.get(HalC2.Streams.state(@thread), "thread")[@thread])

  defp links do
    Map.new(
      Enum.flat_map(thread_links(), fn link ->
        shown =
          {link["number"], if(tombstone?(link), do: :tombstone, else: {:shown, link["source"]})}

        case link["snapshot"] do
          %{"state" => state} -> [shown, {{:snapshot, link["number"]}, state}]
          _ -> [shown]
        end
      end)
    )
  end

  defp key(n),
    do: %{
      "threadId" => @thread,
      "host" => "github.com",
      "repository" => "acme/app",
      "number" => n
    }

  defp url(n), do: "https://github.com/acme/app/pull/#{n}"
end

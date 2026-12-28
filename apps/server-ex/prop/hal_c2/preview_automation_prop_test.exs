defmodule HalC2.PreviewAutomationPropTest do
  @moduledoc """
  `HalC2.PreviewAutomation` against a model of two promises: a new agent
  session goes to the host that is showing the tab it asks about, failing that
  to one holding a live page for it, then the focused and most recently
  focused one, and never to a host with only a snapshot of its browser; and a
  tab belongs to the agent session whose `open` created it, whatever happens
  to the host's connection, until that session forgets it. An open that reuses
  a tab (the one asked for, or the session's current tab) claims nothing; one
  naming no tab whose session has no current tab it may change asks for a new
  one.

  Commands change what the two desktops report (focus, shown tabs, live tabs,
  snapshot-only), start a fresh agent session on a tab (or none), open again
  in a session (reusing its current tab, which outlives its host's connection
  when the session's own, or making a new one), click naming no tab, time out a session's action (its host is
  dropped only when it leaves the status check that follows unanswered too;
  one that answers keeps the session and its current tab), re-register a host,
  and ask whose a tab is or forget it. The test
  process is both desktops and answers each request as the desktop does: on
  the tab it names, else for an open asking for a new tab a new
  `HalC2.Preview` tab, else that desktop's current tab of the thread, which
  is whichever tab it last answered on, whoever asked.

  A click naming no tab acts on the session's current tab, and never on the
  desktop's current tab of the thread: with no current tab of its own it
  fails as finding none.

  A race starts two agent sessions on one thread (two provider instances)
  whose opens both go out before either is answered. Neither has a tab, so
  each asks for a new one and gets it: each tab is its own session's, and
  the first's is the other agent's to the second.

  Hosts also report the tabs a person is using and whether they offer the
  "Work" browser profile. A click on a named tab goes ahead when the session
  opened it, or when no agent did and no person is using it; it is refused
  as the other agent's tab or as in use otherwise. An open in the "Work"
  profile goes to the best host offering it, carrying its id, and is refused
  when no host reports it.

  An open, fresh or in a session that acted, can fail to load: the desktop
  makes its tab (unless the open reuses one) and answers with the error. The
  thread's tabs are then as they were before it, and the session keeps its
  host and current tab.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.PreviewAutomation

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  @hosts ["desk-1", "desk-2"]
  @tabs ["tab-a", "tab-b"]

  property "new sessions route by tab, focus and snapshot, and tabs stay with the session that made them",
    numtests: HalC2.Prop.numtests(100),
    max_size: 40 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            HalC2.Prop.scratch_home("preview-automation")
            # The tab limits have their own property; here they never bind.
            Application.put_env(:hal_c2, :preview_tab_limits, session: 1000, mc: 1000)
            HalC2.Prop.start_services([HalC2.Preview, PreviewAutomation])
            Process.put(:connections, %{})
            Process.put(:made, %{})
            Process.put(:desk, %{})
            Enum.each(@hosts, &register/1)
            {history, state, result} = run_commands(__MODULE__, cmds)
            HalC2.Prop.stop_services()
            Application.delete_env(:hal_c2, :preview_tab_limits)
            flush()

            (result == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  # --- model ------------------------------------------------------------------

  # hosts: id => what it reports and when it last focused (or connected);
  # sessions: slot => the host it is assigned to, nil once that host's connection
  # went (`last` is then the host), and its current tab, kept past that only when
  # the session's own; owners: tab => the session whose open
  # created it; made: how many tabs opens have created, `{:made, n}` naming
  # the nth. Hosts connect in order, so desk-2 starts as the more recently focused.
  def initial_state do
    %{
      next: 0,
      order: 2,
      made: 0,
      hosts: %{
        "desk-1" => host(1),
        "desk-2" => host(2)
      },
      sessions: %{},
      owners: %{}
    }
  end

  defp host(order),
    do: %{
      focused: false,
      order: order,
      visible: [],
      live: [],
      snapshot: false,
      controlled: [],
      work: false
    }

  def command(state) do
    frequency(
      [
        {4,
         {:call, __MODULE__, :report,
          [oneof(@hosts), bool(), tabs(), tabs(), snapshot(), list(any_tab(state)), bool()]}},
        {4, {:call, __MODULE__, :session, [state.next, maybe_tab(), state.made]}},
        {1, {:call, __MODULE__, :profiled, [state.next, state.made]}},
        {2, {:call, __MODULE__, :refused, [integer(0, state.next)]}},
        {1, {:call, __MODULE__, :race, [state.next, state.made]}},
        {3, {:call, __MODULE__, :reconnect, [oneof(@hosts)]}},
        {2, {:call, __MODULE__, :ownership, [session_slot(state), any_tab(state)]}}
      ] ++
        if(state.next == 0,
          do: [],
          else: [
            {3, {:call, __MODULE__, :reopen, [started(state), state.made]}},
            {3, {:call, __MODULE__, :act, [started(state), any_tab(state)]}},
            {2, {:call, __MODULE__, :blind, [started(state)]}},
            {2, {:call, __MODULE__, :forget, [session_slot(state), any_tab(state)]}}
          ]
        ) ++
        case for {slot, %{host: h, current: t}} <- state.sessions,
                 h != nil and t != nil and refusal(state, slot, t) == nil,
                 do: slot do
          [] -> []
          hosted -> [{2, {:call, __MODULE__, :time_out, [oneof(hosted), bool()]}}]
        end
    )
  end

  defp tabs, do: list(oneof(@tabs))
  defp snapshot, do: frequency([{4, false}, {1, true}])
  defp maybe_tab, do: frequency([{4, oneof(@tabs)}, {1, nil}])
  defp session_slot(state), do: integer(0, max(state.next, 1))
  defp started(state), do: integer(0, state.next - 1)

  defp any_tab(%{made: 0}), do: oneof(@tabs)
  defp any_tab(state), do: oneof(@tabs ++ for(n <- 0..(state.made - 1), do: {:made, n}))

  def precondition(state, {:call, _, :session, [slot, _, made]}),
    do: slot == state.next and made == state.made

  def precondition(state, {:call, _, :profiled, [slot, made]}),
    do: slot == state.next and made == state.made

  def precondition(state, {:call, _, :act, [slot, _tab]}), do: slot < state.next
  def precondition(state, {:call, _, :blind, [slot]}), do: slot < state.next
  def precondition(state, {:call, _, :refused, [slot]}), do: slot <= state.next

  def precondition(state, {:call, _, :race, [slot, made]}),
    do: slot == state.next and made == state.made

  def precondition(state, {:call, _, :reopen, [slot, made]}),
    do: slot < state.next and made == state.made

  # Its click goes to its current tab, which it must have and be allowed to change.
  def precondition(state, {:call, _, :time_out, [slot, _alive]}),
    do:
      state.sessions[slot][:host] != nil and state.sessions[slot].current != nil and
        refusal(state, slot, state.sessions[slot].current) == nil

  def precondition(_state, _call), do: true

  def next_state(
        state,
        _result,
        {:call, _, :report, [id, focused, visible, live, snapshot, controlled, work]}
      ) do
    order = if focused, do: state.order + 1, else: state.order
    old = state.hosts[id]

    updated = %{
      old
      | focused: focused,
        order: if(focused, do: order, else: old.order),
        visible: Enum.uniq(visible),
        live: Enum.uniq(live),
        snapshot: snapshot,
        controlled: Enum.uniq(controlled),
        work: work
    }

    %{state | order: order, hosts: Map.put(state.hosts, id, updated)}
  end

  def next_state(state, _result, {:call, _, :session, [slot, tab, _made]}) do
    state = Map.put(state, :next, slot + 1)

    if refusal(state, slot, tab),
      do: opened(state, slot, nil, nil),
      else: opened(state, slot, expected_host(state, tab), tab)
  end

  # Each session's open makes its own tab. The second session is not modelled
  # beyond owning its tab, as no later command acts as it.
  def next_state(state, _result, {:call, _, :race, [slot, _made]}) do
    state = state |> Map.put(:next, slot + 1) |> opened(slot, expected_host(state, nil), nil)

    if state.sessions[slot].host,
      do: %{
        state
        | made: state.made + 1,
          owners: Map.put(state.owners, {:made, state.made}, {:claude, slot})
      },
      else: state
  end

  def next_state(state, _result, {:call, _, :profiled, [slot, _made]}) do
    state = Map.put(state, :next, slot + 1)

    case expected_profiled(state) do
      {id, _profile} -> opened(state, slot, id, nil)
      _ -> opened(state, slot, nil, nil)
    end
  end

  # A click that goes ahead makes its tab the session's current one, on the
  # host it reached.
  def next_state(state, _result, {:call, _, :act, [slot, tab]}) do
    case expected_act(state, slot, tab) do
      id when id in @hosts ->
        %{state | sessions: Map.put(state.sessions, slot, %{host: id, current: tab})}

      _ ->
        state
    end
  end

  # A click in a tab kept past its host's connection assigns the host it reached.
  def next_state(state, _result, {:call, _, :blind, [slot]}) do
    case expected_blind(state, slot) do
      {id, tab} -> %{state | sessions: Map.put(state.sessions, slot, %{host: id, current: tab})}
      _ -> state
    end
  end

  # Its current tab is reused, on its live host or, for one kept past its host's
  # connection, wherever it routes; with none it routes afresh. (A current tab the
  # session may not change gives way to a new one.)
  def next_state(state, _result, {:call, _, :reopen, [slot, _made]}) do
    case state.sessions[slot] do
      %{host: id, current: current} when id != nil ->
        opened(state, slot, id, if(refusal(state, slot, current), do: nil, else: current))

      session ->
        opened(state, slot, routed(state, slot), session[:current])
    end
  end

  # A failed open makes no tab and leaves a live session's current tab as it
  # was; a session without a host is assigned as the open routed.
  def next_state(state, _result, {:call, _, :refused, [slot]}) do
    state = Map.put(state, :next, max(state.next, slot + 1))

    case state.sessions[slot] do
      %{host: id} when id != nil ->
        state

      _ ->
        case routed(state, slot) do
          nil ->
            state

          id ->
            session = %{host: id, current: state.sessions[slot][:current]}
            %{state | sessions: Map.put(state.sessions, slot, session)}
        end
    end
  end

  # A host that answers the status check keeps its sessions as they were.
  def next_state(state, _result, {:call, _, :time_out, [_slot, true]}), do: state

  def next_state(state, _result, {:call, _, :time_out, [slot, false]}),
    do: reregistered(state, state.sessions[slot].host)

  def next_state(state, _result, {:call, _, :reconnect, [id]}), do: reregistered(state, id)

  # A forgotten tab is no session's current tab any more, nor its last host's.
  def next_state(state, _result, {:call, _, :forget, [slot, tab]}) do
    if state.owners[tab] == slot do
      sessions =
        Map.new(state.sessions, fn
          {s, %{current: ^tab, host: host}} -> {s, %{host: host, current: nil}}
          other -> other
        end)

      %{state | owners: Map.delete(state.owners, tab), sessions: sessions}
    else
      state
    end
  end

  def next_state(state, _result, _call), do: state

  # An open by `slot` reaching host `id` (or none, which changes nothing): with no
  # tab it makes one, the session's own; a tab it names is only reused.
  defp opened(state, slot, nil, _tab),
    do: %{
      state
      | sessions: Map.put_new(state.sessions, slot, %{host: nil, current: nil})
    }

  defp opened(state, slot, id, nil) do
    tab = {:made, state.made}

    %{
      state
      | made: state.made + 1,
        owners: Map.put(state.owners, tab, slot),
        sessions: Map.put(state.sessions, slot, %{host: id, current: tab})
    }
  end

  defp opened(state, slot, id, tab),
    do: %{state | sessions: Map.put(state.sessions, slot, %{host: id, current: tab})}

  # Where an open naming no tab goes: the session's live host, else where it routes.
  defp refused_route(state, slot), do: state.sessions[slot][:host] || routed(state, slot)

  # Where a session with no live host goes for `tab`, or else the current tab it
  # kept: its last host, unless another serves that tab better.
  defp routed(state, slot, tab \\ nil) do
    session = state.sessions[slot]
    expected_host(state, tab || session[:current], fn _ -> true end, session[:last])
  end

  # A click by `slot` naming no tab: its host's id and the tab it acted on,
  # its current one, or the error it is refused with. With no current tab it
  # finds none, once there is a host to ask.
  defp expected_blind(state, slot) do
    host = refused_route(state, slot)
    current = state.sessions[slot][:current]

    cond do
      host == nil -> "PreviewAutomationNoAvailableHostError"
      current == nil -> "PreviewAutomationTabNotFoundError"
      refusal = refusal(state, slot, current) -> refusal
      true -> {host, current}
    end
  end

  # A host's new connection: its sessions lose their assignment, but never their
  # own tabs, the current one included; it starts unfocused, reporting nothing, as
  # the latest to connect.
  defp reregistered(state, id) do
    sessions =
      Map.new(state.sessions, fn
        {slot, %{host: ^id, current: tab}} ->
          if tab != nil and state.owners[tab] == slot,
            do: {slot, %{host: nil, current: tab, last: id}},
            else: {slot, %{host: nil, current: nil}}

        other ->
          other
      end)

    order = state.order + 1
    %{state | order: order, sessions: sessions, hosts: Map.put(state.hosts, id, host(order))}
  end

  # A click by `slot` on `tab`: its host's id, or the error it is refused with.
  defp expected_act(state, slot, tab),
    do: refusal(state, slot, tab) || acting_host(state, slot, tab)

  # Why `slot` may not change `tab`, or nil when it may.
  defp refusal(_state, _slot, nil), do: nil

  defp refusal(state, slot, tab) do
    cond do
      state.owners[tab] == slot ->
        nil

      state.owners[tab] != nil ->
        "PreviewAutomationTabOtherAgentError"

      Enum.any?(state.hosts, fn {_, h} -> tab in h.controlled end) ->
        "PreviewAutomationTabInUseError"

      true ->
        nil
    end
  end

  defp acting_host(state, slot, tab),
    do:
      state.sessions[slot][:host] || routed(state, slot, tab) ||
        "PreviewAutomationNoAvailableHostError"

  # A fresh open in "Work": the host offering it and the id the request
  # carries, nil with none able to take it, or refused when no host reports it.
  defp expected_profiled(state) do
    if Enum.any?(state.hosts, fn {_, h} -> h.work end) do
      case expected_host(state, nil, & &1.work) do
        nil -> nil
        id -> {id, "work"}
      end
    else
      "PreviewAutomationUnknownProfileError"
    end
  end

  # The host a fresh session asking about `tab` should reach.
  defp expected_host(state, tab, offers \\ fn _ -> true end, last \\ nil) do
    state.hosts
    |> Enum.reject(fn {_id, h} -> h.snapshot or not offers.(h) end)
    |> Enum.max_by(
      fn {id, h} -> {tier(h, tab), id == last, h.focused, h.order} end,
      fn -> nil end
    )
    |> case do
      nil -> nil
      {id, _} -> id
    end
  end

  defp tier(_host, nil), do: 0

  defp tier(host, tab) do
    cond do
      tab in host.visible -> 2
      tab in host.live -> 1
      true -> 0
    end
  end

  def postcondition(state, {:call, _, :session, [slot, tab, _made]}, result),
    do: result == (refusal(state, slot, tab) || expected_host(state, tab))

  def postcondition(state, {:call, _, :profiled, _}, result),
    do: result == expected_profiled(state)

  def postcondition(state, {:call, _, :refused, [slot]}, result) do
    case refused_route(state, slot) do
      nil -> result == nil
      id -> result == {id, :unchanged}
    end
  end

  def postcondition(state, {:call, _, :blind, [slot]}, result),
    do: result == expected_blind(state, slot)

  def postcondition(state, {:call, _, :act, [slot, tab]}, result),
    do: result == expected_act(state, slot, tab)

  def postcondition(state, {:call, _, :race, _}, result) do
    case expected_host(state, nil) do
      nil -> result == nil
      id -> result == {id, :own, :other_agent, :own}
    end
  end

  def postcondition(state, {:call, _, :reopen, [slot, _made]}, result),
    do: result == refused_route(state, slot)

  def postcondition(state, {:call, _, :time_out, [slot, alive]}, result),
    do: result == {state.sessions[slot].host, alive}

  def postcondition(state, {:call, _, :ownership, [slot, tab]}, result) do
    expected =
      case state.owners[tab] do
        nil -> :not_agent
        ^slot -> :own
        _ -> :other_agent
      end

    result == expected
  end

  def postcondition(_state, _call, _result), do: true

  # --- calls -----------------------------------------------------------------

  def report(id, focused, visible, live, snapshot, controlled, work) do
    PreviewAutomation.focus_host(%{
      "clientId" => id,
      "environmentId" => "env",
      "connectionId" => Process.get(:connections)[id],
      "focused" => focused,
      "visibleTabIds" => Enum.uniq(visible),
      "liveTabIds" => Enum.uniq(live),
      "snapshotOnly" => snapshot,
      "controlledTabIds" => controlled |> Enum.map(&real/1) |> Enum.uniq(),
      "browserProfiles" =>
        if(work, do: [%{"id" => "work", "name" => "Work", "kind" => "persistent"}], else: [])
    })

    :ok
  end

  # A fresh agent session's first action, an open of `tab` (or none); the
  # host's id, or nil when none would take it.
  def session(slot, tab, made), do: open(slot, if(tab, do: [tab_id: tab], else: []), made)

  # An open in a session that already acted, naming no tab.
  def reopen(slot, made), do: open(slot, [], made)

  # A fresh session's open in the profile "Work", named in another case: the
  # host's id and the profile id its request carried, nil when no host would
  # take it, or the error it is refused with.
  def profiled(slot, made) do
    case open(slot, [], made, %{"profile" => "WORK"}) do
      id when id in @hosts -> {id, Process.get(:last_input)["profileId"]}
      other -> other
    end
  end

  # A session's click on `tab` by its id: the host that carried it out, or the
  # error it was refused with.
  def act(slot, tab) do
    # The process dictionary holds the made tabs, so resolve before the task.
    opts = [tab_id: real(tab)]
    task = Task.async(fn -> PreviewAutomation.invoke(scope(slot), "click", %{}, opts) end)

    receive do
      {:hal_c2_preview_automation, _, id,
       %{"type" => "request", "connectionId" => connection, "request" => request}} ->
        serve(id, connection, request, nil)
        {:ok, _} = Task.await(task)
        id

      {ref, {:error, %{"_tag" => tag}}} when ref == task.ref ->
        Process.demonitor(ref, [:flush])
        tag
    end
  end

  # A session's click naming no tab: the host that carried it out and the tab
  # the desktop clicked, or the error it was refused with.
  def blind(slot) do
    task = Task.async(fn -> PreviewAutomation.invoke(scope(slot), "click", %{}, []) end)

    receive do
      {:hal_c2_preview_automation, _, id,
       %{"type" => "request", "connectionId" => connection, "request" => request}} ->
        tab = serve(id, connection, request, nil)
        {:ok, _} = Task.await(task)
        {id, modelled(tab)}

      {ref, {:error, %{"_tag" => tag}}} when ref == task.ref ->
        Process.demonitor(ref, [:flush])
        tag
    end
  end

  # An open naming no tab whose page fails to load: the desktop makes a tab
  # unless the request names one, and answers with the error. The host's id
  # and whether the thread's tabs are as before (`:unchanged`), or nil when no
  # host would take it.
  def refused(slot) do
    thread = scope(slot).thread_id
    before = tab_ids(thread)
    task = Task.async(fn -> PreviewAutomation.invoke(scope(slot), "open", %{}, []) end)

    receive do
      {:hal_c2_preview_automation, _, id,
       %{"type" => "request", "connectionId" => connection, "request" => request}} ->
        tab =
          request["tabId"] ||
            then(HalC2.Preview.open(%{"threadId" => thread}), fn {:ok, s} -> s["tabId"] end)

        PreviewAutomation.respond(%{
          "clientId" => id,
          "connectionId" => connection,
          "requestId" => request["requestId"],
          "ok" => false,
          "error" => %{"_tag" => "PreviewAutomationNavigationError", "tabId" => tab}
        })

        {:error, _} = Task.await(task)
        {id, if(tab_ids(thread) == before, do: :unchanged, else: tab_ids(thread))}

      {ref, {:error, _}} when ref == task.ref ->
        Process.demonitor(ref, [:flush])
        nil
    end
  end

  defp tab_ids(thread) do
    {:ok, %{"sessions" => sessions}} = HalC2.Preview.list(%{"threadId" => thread})
    sessions |> Enum.map(& &1["tabId"]) |> Enum.sort()
  end

  # Answered by whichever desktop got it, as the desktop does (see `serve/4`).
  defp open(slot, opts, made, input \\ %{}) do
    task = Task.async(fn -> PreviewAutomation.invoke(scope(slot), "open", input, opts) end)

    receive do
      {:hal_c2_preview_automation, _, id,
       %{"type" => "request", "connectionId" => connection, "request" => request}} ->
        Process.put(:last_input, request["input"])
        serve(id, connection, request, made)
        {:ok, _} = Task.await(task)
        id

      {ref, {:error, error}} when ref == task.ref ->
        # No request was sent: the call answered at once, with no host or refused.
        Process.demonitor(ref, [:flush])
        if error["_tag"] == "PreviewAutomationNoAvailableHostError", do: nil, else: error["_tag"]
    end
  end

  # Two fresh sessions of thread `slot`, `codex` then `claude`, open with no
  # tab; both requests go out before either is answered. The host's id, whose
  # the first's tab is to each, and whose the second's is to the second; nil
  # when no host would take them.
  def race(slot, made) do
    first = Task.async(fn -> PreviewAutomation.invoke(scope(slot), "open", %{}, []) end)

    receive do
      {:hal_c2_preview_automation, _, id,
       %{"type" => "request", "connectionId" => connection, "request" => request}} ->
        second = scope(slot, "claude")
        other = Task.async(fn -> PreviewAutomation.invoke(second, "open", %{}, []) end)

        assert_receive {:hal_c2_preview_automation, _, ^id,
                        %{"type" => "request", "request" => other_request}}

        mine = serve(id, connection, request, made)
        {:ok, _} = Task.await(first)
        theirs = serve(id, connection, other_request, made + 1)
        {:ok, _} = Task.await(other)

        {id, PreviewAutomation.tab_ownership(scope(slot), mine),
         PreviewAutomation.tab_ownership(second, mine),
         PreviewAutomation.tab_ownership(second, theirs)}

      {ref, {:error, _}} when ref == first.ref ->
        Process.demonitor(ref, [:flush])
        nil
    end
  end

  # A session's action its host never answers: the broker's timer fires now
  # and the host is sent a status check. A host that is `alive` answers it and
  # keeps its connection; one that is not leaves it unanswered until its timer
  # fires too, so the host is dropped, its stream ends, and it registers again.
  # Its id, and whether the error said the host was still answering.
  def time_out(slot, alive) do
    task = Task.async(fn -> PreviewAutomation.invoke(scope(slot), "click", %{}) end)

    assert_receive {:hal_c2_preview_automation, _, id,
                    %{"type" => "request", "connectionId" => connection, "request" => request}}

    send(Process.whereis(PreviewAutomation), {:timeout, request["requestId"]})

    assert_receive {:hal_c2_preview_automation, _, ^id,
                    %{"type" => "request", "request" => %{"operation" => "status"} = probe}}

    if alive do
      PreviewAutomation.respond(%{
        "clientId" => id,
        "connectionId" => connection,
        "requestId" => probe["requestId"],
        "ok" => true,
        "result" => %{}
      })
    else
      send(Process.whereis(PreviewAutomation), {:probe_timeout, connection, probe["requestId"]})
    end

    {:error, %{"_tag" => "PreviewAutomationTimeoutError", "hostResponding" => responding}} =
      Task.await(task)

    if alive do
      refute_received {:hal_c2_preview_automation, _, ^id, :end}
    else
      assert_receive {:hal_c2_preview_automation, _, ^id, :end}
      register(id)
    end

    {id, responding}
  end

  # The same desktop registering again, which replaces its connection.
  def reconnect(id), do: register(id)

  def ownership(slot, tab), do: PreviewAutomation.tab_ownership(scope(slot), real(tab))

  def forget(slot, tab) do
    PreviewAutomation.forget_tab(scope(slot), real(tab))
    # A call after the cast is served after it.
    PreviewAutomation.tab_ownership(scope(slot), tab)
    :ok
  end

  defp register(id) do
    {:ok, connection} =
      PreviewAutomation.connect(%{"clientId" => id, "environmentId" => "env"}, self())

    Process.put(:connections, Map.put(Process.get(:connections), id, connection))
    :ok
  end

  # Desktop `id`'s answer to `request`, as `PreviewAutomationHost` gives it:
  # the tab the request names; else, for an open asking for a new tab (or
  # with none to reuse), a new tab of the thread, recorded as `{:made, made}`;
  # else its current tab of the thread, whichever it last answered on. The tab.
  defp serve(id, connection, request, made) do
    thread = request["threadId"]
    current = Process.get(:desk)[{id, thread}]

    tab =
      cond do
        request["tabId"] ->
          request["tabId"]

        request["operation"] == "open" and
            (request["input"]["reuseExistingTab"] == false or current == nil) ->
          {:ok, s} = HalC2.Preview.open(%{"threadId" => thread})
          Process.put(:made, Map.put(Process.get(:made), made, s["tabId"]))
          s["tabId"]

        true ->
          current
      end

    Process.put(:desk, Map.put(Process.get(:desk), {id, thread}, tab))

    PreviewAutomation.respond(%{
      "clientId" => id,
      "connectionId" => connection,
      "requestId" => request["requestId"],
      "ok" => true,
      "result" => %{"tabId" => tab}
    })

    tab
  end

  defp scope(slot, instance \\ "codex"), do: %{thread_id: "th-#{slot}", instance: instance}
  defp real({:made, n}), do: Process.get(:made)[n]
  defp real(tab), do: tab

  defp modelled(tab) do
    case Enum.find(Process.get(:made), fn {_n, real} -> real == tab end) do
      {n, _} -> {:made, n}
      nil -> tab
    end
  end

  defp flush do
    receive do
      _ -> flush()
    after
      0 -> :ok
    end
  end
end

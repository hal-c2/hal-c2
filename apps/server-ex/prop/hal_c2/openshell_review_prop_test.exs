defmodule HalC2.OpenShellReviewPropTest do
  @moduledoc """
  `HalC2.OpenShell.Review` (#1412) against a model of a review sandbox's lease, over
  any sequence of reviews opened (some on a gateway whose answers to their setup come
  too late, some whose caller ends while their sandbox is made), stopped, past their budget or their time, ended
  threads forgotten, sandboxes left on the gateway from before, reconciles and
  restarts of the review process, reaps (some on a gateway that will not list
  sandboxes or providers), and a gateway that for a while only accepts provider
  deletions. The gateway is the TLS fake, each sandbox a directory of its own. The
  promises:

    * a review opens once: a thread stopped before its sandbox was made gets none
      while its end is kept;
    * a review whose setup calls the gateway answered too late, a provider or sandbox
      made before its answer was lost among them, still opens once tried again
      (#1900), as does one whose sandbox Podman refused as busy, its record kept
      (#2543), or whose checkout's upload was dropped (#3924), or cut off with its
      connection or stream (#3990);
    * a review whose sandbox was lost before its agent could start is refused as one a
      new sandbox may get through, and leaves nothing, also when the gateway refuses to
      delete the sandbox at first; its thread can open again (#3924);
    * a review whose caller ends while its sandbox is made leaves no sandbox, provider
      or token, and its thread ends as a close ends it, so no later opening of it is
      taken by that deletion (#2007);
    * a review whose opener goes on only after the review process restarted, which
      then watches no one, gets no token and makes nothing (#2139);
    * a review whose sandbox came without its CPU and memory limits is refused, and
      leaves no sandbox, provider, token or binding; its thread can open again (#1854);
    * a thread's sandbox is the first owner's to open or close it: another owner's
      open or close is refused and changes nothing, until a restart, or its end
      being forgotten, forgets owners;
    * a review has a binding and a broker token exactly while it is open, and its
      sandbox and provider are on the gateway meanwhile;
    * a review ends once, keeping the first reason it ended for until that is
      forgotten, which only an ended review's is, and its sandbox and provider are
      deleted, also when the gateway refuses to delete the sandbox at first (#3618);
    * spending is counted per key, its latest value, and only past the budget does
      the review end;
    * a reconcile deletes what was left from before and nothing that is open;
    * a restart keeps no binding, and deletes every review sandbox there was, one whose
      deletion the gateway had refused so far among them; that deletion ends with the
      review process that asked for it;
    * a provider whose deletion the gateway only accepted is not taken as gone: it is
      asked for again by the next reconcile, restart or reap, a reap reports it as
      left behind, and it goes once the gateway deletes again;
    * a reap whose gateway does not list one kind still deletes the other kind past
      its lease, and reports the listing that failed;
    * another HAL-C2 home's review sandboxes, with this MC's environment id on the
      same gateway (a copied home), are never deleted.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.OpenShell
  alias HalC2.OpenShell.{Broker, Client, Review}
  alias HalC2.Test.{FakeOpenShell, FakeSandbox}

  @moduletag timeout: :infinity

  # Long enough for anything here to arrive; reaching it fails the case.
  @wait 10_000
  @budget 100
  @threads ~w(T1 T2 T3)
  @owners ~w(code-review other)
  # Setup calls whose answers come too late, fewer for each than `Review` tries it, and
  # creates Podman refuses as busy (`:busy`, each keeping the gateway's record), and
  # uploads of the checkout dropped once they were written (`:dropped`), or whose
  # connection (`:closed`) or stream (`:ended`) broke then (#3990).
  @losses [
    [],
    ["CreateProvider"],
    ~w(GetProviderProfile CreateProvider CreateProvider),
    ["CreateSandbox"],
    [:busy, :busy],
    [:dropped, :dropped],
    [:closed, :ended],
    ["CreateSandbox", :dropped]
  ]
  # What the gateway answers each upload of a checkout whose sandbox is lost.
  @lost [
    [{5, "sandbox not found"}],
    [{9, "sandbox is not ready"}],
    List.duplicate({14, "relay channel dropped"}, 3),
    [:closed, :ended, :ended]
  ]

  property "a review sandbox is open exactly while its review is, and ends once",
    numtests: HalC2.Prop.numtests(25),
    max_size: 15 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            {history, state, result} = run_case(cmds)

            (result == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  # From main check run 51933032815: the retry of a create whose answer was lost deletes
  # the thread's sandbox first, and that notice passed for the refused close's deletion.
  # The wait between tries keeps that deletion under way for a step that looks too early.
  test "a sandbox made at the second try goes when its close is refused at first" do
    replay(
      [
        {:open, ["T3", "other", ["CreateSandbox", :dropped]]},
        {:close_refused, ["T3", "other", 3]}
      ],
      50
    )
  end

  # A refused close asks a stalled gateway for the provider at each try; the notices left
  # of it passed for the deletion the reconcile then makes.
  test "a provider a stalled gateway was asked for more than once goes at the next reconcile" do
    replay([
      {:open, ["T1", "other", []]},
      {:stall, [true]},
      {:close_refused, ["T1", "other", 3]},
      {:stall, [false]},
      {:reconcile, []}
    ])
  end

  defp replay(steps, backoff \\ 0) do
    Process.flag(:trap_exit, true)

    cmds =
      for {{name, args}, i} <- Enum.with_index(steps, 1),
          do: {:set, {:var, i}, {:call, __MODULE__, name, args}}

    {history, state, result} = run_case(cmds, backoff)
    assert result == :ok, HalC2.Prop.report(cmds, history, state, result)
  end

  # Runs `cmds` on a home, a gateway and a review process of their own, a call to the
  # gateway tried again after `backoff` ms at first.
  defp run_case(cmds, backoff \\ 0) do
    home = HalC2.Prop.scratch_home("openshell-review")
    level = Logger.level()
    Logger.configure(level: :none)
    key = System.get_env("OPENAI_API_KEY")
    System.put_env("OPENAI_API_KEY", "sk-prop-key")

    Application.put_env(:hal_c2, :openshell_broker,
      host: "127.0.0.1",
      bind: "127.0.0.1",
      ips: ["127.0.0.1"]
    )

    Application.put_env(:hal_c2, :service_user_home, Path.join(home, "user"))
    Application.put_env(:hal_c2, :service_platform, {:unix, :linux})
    Application.put_env(:hal_c2, :openshell_setup_backoff, backoff)

    roots = Path.join(home, "sandboxes")
    sink = spawn(fn -> discard() end)

    gateway =
      FakeOpenShell.start(OpenShell.pki_dir(),
        notify: self(),
        exec: fn command, io, start ->
          root = Path.join(roots, start.sandbox)
          File.mkdir_p!(root)
          checkout_hold(command)

          FakeSandbox.exec(root, sink, fn ->
            :persistent_term.get({__MODULE__, :sandbox}, [])
          end).(command, io, start)
        end
      )

    FakeOpenShell.install!(gateway)

    Process.put(:review_prop, %{
      gateway: gateway,
      repo: repo!(home),
      roots: roots,
      left: [],
      others: [],
      deleted: [],
      swept: []
    })

    HalC2.Prop.start_services([
      {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
      HalC2.Settings,
      Review
    ])

    settle()

    try do
      run_commands(__MODULE__, cmds)
    after
      HalC2.Prop.stop_services()
      Supervisor.stop(gateway.server)
      Process.exit(sink, :kill)
      Application.delete_env(:hal_c2, :openshell_broker)
      Application.delete_env(:hal_c2, :service_user_home)
      Application.delete_env(:hal_c2, :service_platform)
      Application.delete_env(:hal_c2, :openshell_setup_backoff)

      if key,
        do: System.put_env("OPENAI_API_KEY", key),
        else: System.delete_env("OPENAI_API_KEY")

      Logger.configure(level: level)
      File.rm_rf!(home)
    end
  end

  # --- model ----------------------------------------------------------------------

  # threads: by id, `:open` with its `spent` counts, or `{:ended, reason}`; one not
  # there is fresh. left: sandboxes put on the gateway since the last reconcile, each
  # with its provider. others: another home's sandboxes put there, which stay.
  # stalled: the gateway only accepts provider deletions; pending: the providers it
  # accepted deleting and kept. bare: left sandboxes whose provider was asked to go by
  # a reap that could not list sandboxes.
  # owners: by thread, the first owner to open or close its sandbox.
  def initial_state,
    do: %{threads: %{}, owners: %{}, left: 0, others: 0, stalled: false, pending: [], bare: []}

  def command(state) do
    open = for {t, %{spent: _}} <- state.threads, do: t

    frequency(
      [
        {4, {:call, __MODULE__, :open, [oneof(@threads), oneof(@owners), oneof(@losses)]}},
        {1, {:call, __MODULE__, :open_ended, [oneof(@threads), oneof(@owners)]}},
        {1, {:call, __MODULE__, :open_restarted, [oneof(@threads), oneof(@owners)]}},
        {1, {:call, __MODULE__, :open_unlimited, [oneof(@threads), oneof(@owners)]}},
        {2,
         {:call, __MODULE__, :open_lost,
          [oneof(@threads), oneof(@owners), oneof(@lost), range(0, 2)]}},
        {3,
         {:call, __MODULE__, :close,
          [oneof(@threads), oneof(["stopped", "discarded"]), oneof(@owners)]}},
        {1, {:call, __MODULE__, :left_behind, []}},
        {1, {:call, __MODULE__, :other_home_left, []}},
        {1, {:call, __MODULE__, :reconcile, []}},
        {1, {:call, __MODULE__, :restart, []}},
        {1, {:call, __MODULE__, :forget, [oneof(@threads)]}},
        {2, {:call, __MODULE__, :stall, [boolean()]}}
      ] ++
        if(open == [],
          do: [
            {2, {:call, __MODULE__, :reap, []}},
            {1, {:call, __MODULE__, :reap_unlisted, [oneof(["ListSandboxes", "ListProviders"])]}}
          ],
          else: []
        ) ++
        if(open == [],
          do: [],
          else: [
            {4, {:call, __MODULE__, :spent, [oneof(open), oneof(["m1", "m2"]), range(0, 70)]}},
            {1, {:call, __MODULE__, :deadline, [oneof(open)]}},
            {2, {:call, __MODULE__, :close_refused, [oneof(open), oneof(@owners), range(1, 3)]}},
            {2, {:call, __MODULE__, :close_restarted, [oneof(open), oneof(@owners)]}}
          ]
        )
    )
  end

  # A provider the gateway kept takes its name: a review of that thread cannot open
  # until it goes (`CreateProvider` refuses it).
  def precondition(state, {:call, _, op, [t, _owner | _]})
      when op in [:open, :open_unlimited, :open_lost],
      do: not open?(state, t) and Review.name(t) not in state.pending

  # Only an open that gets as far as the checkout can end there.
  def precondition(state, {:call, _, :open_ended, [t, owner]}),
    do:
      state.threads[t] == nil and not theirs?(state, t, owner) and
        Review.name(t) not in state.pending

  # Only an open of a fresh thread gets as far as its token.
  def precondition(state, {:call, _, :open_restarted, [t, owner]}),
    do:
      state.threads[t] == nil and not theirs?(state, t, owner) and
        Review.name(t) not in state.pending

  # A reap here deletes everything past a far deadline, open reviews' sandboxes too.
  def precondition(state, {:call, _, op, _}) when op in [:reap, :reap_unlisted],
    do: not Enum.any?(Map.keys(state.threads), &open?(state, &1))

  def precondition(state, {:call, _, op, [t | _]}) when op in [:spent, :deadline],
    do: open?(state, t)

  # Only the owner's close of an open review deletes a sandbox to be refused.
  def precondition(state, {:call, _, op, [t, owner | _]})
      when op in [:close_refused, :close_restarted],
      do: open?(state, t) and not theirs?(state, t, owner)

  def precondition(state, {:call, _, :left_behind, []}), do: state.left < 2
  def precondition(state, {:call, _, :other_home_left, []}), do: state.others < 2
  def precondition(_state, _call), do: true

  def next_state(state, _result, call), do: model(state, call)

  defp model(state, {:call, _, :open, [t, owner, _lost]}) do
    cond do
      theirs?(state, t, owner) -> state
      Map.has_key?(state.threads, t) -> claimed(state, t, owner)
      true -> put_in(claimed(state, t, owner).threads[t], %{spent: %{}})
    end
  end

  # Refused once its sandbox is made: the thread stays as it was, its owner claimed,
  # and the provider it made is asked to go.
  defp model(state, {:call, _, :open_unlimited, [t, owner]}) do
    cond do
      theirs?(state, t, owner) -> state
      Map.has_key?(state.threads, t) -> claimed(state, t, owner)
      true -> kept(claimed(state, t, owner), [Review.name(t)])
    end
  end

  defp model(state, {:call, _, :open_lost, [t, owner, _answers, _times]}),
    do: model(state, {:call, __MODULE__, :open_unlimited, [t, owner]})

  # The thread ends as a close ends it, its owner claimed, and its provider is asked
  # to go.
  defp model(state, {:call, _, :open_ended, [t, owner]}),
    do: kept(ended(claimed(state, t, owner), t, "closed"), [Review.name(t)])

  defp model(state, {:call, _, :close, [t, reason, owner]}) do
    if theirs?(state, t, owner), do: state, else: ended(claimed(state, t, owner), t, reason)
  end

  defp model(state, {:call, _, :close_refused, [t, owner, _times]}),
    do: model(state, {:call, __MODULE__, :close, [t, "stopped", owner]})

  defp model(state, {:call, _, :deadline, [t]}), do: ended(state, t, "time")

  # An ended thread is forgotten, its owner too, and is fresh again; any other stays.
  defp model(state, {:call, _, :forget, [t]}) do
    case state.threads[t] do
      {:ended, _} ->
        %{state | threads: Map.delete(state.threads, t), owners: Map.delete(state.owners, t)}

      _ ->
        state
    end
  end

  defp model(state, {:call, _, :spent, [t, key, n]}) do
    counts = Map.put(state.threads[t].spent, key, n)

    if Enum.sum(Map.values(counts)) > @budget,
      do: ended(state, t, "tokens"),
      else: put_in(state.threads[t].spent, counts)
  end

  defp model(state, {:call, _, :left_behind, []}), do: %{state | left: state.left + 1}
  defp model(state, {:call, _, :other_home_left, []}), do: %{state | others: state.others + 1}
  defp model(state, {:call, _, :stall, [on]}), do: %{state | stalled: on}

  # Both ask for every provider no open review holds to go, the pending ones too.
  defp model(state, {:call, _, :reconcile, []}),
    do: kept(%{state | left: 0, bare: []}, held(state))

  defp model(state, {:call, _, :reap, []}), do: reaped(state, nil)
  defp model(state, {:call, _, :reap_unlisted, [method]}), do: reaped(state, method)

  # The open is refused once its review process restarted, which is all it changes.
  defp model(state, {:call, _, :open_restarted, _}),
    do: model(state, {:call, __MODULE__, :restart, []})

  # The close's own deletion never got the sandbox: the restart's reconcile does.
  defp model(state, {:call, _, :close_restarted, [t, owner]}) do
    state
    |> model({:call, __MODULE__, :close, [t, "stopped", owner]})
    |> model({:call, __MODULE__, :restart, []})
  end

  # The review process's tables go with it: no binding, and no ending, is kept.
  defp model(state, {:call, _, :restart, []}) do
    open = for {t, %{spent: _}} <- state.threads, do: Review.name(t)

    kept(
      %{initial_state() | others: state.others, stalled: state.stalled, pending: state.pending},
      open ++ held(state)
    )
  end

  # A reap with every review closed. Without sandboxes listed, the left ones stay and
  # every provider is asked to go; without providers listed, the left ones go with
  # theirs and no other provider is asked.
  defp reaped(state, unlisted) do
    {_deleted, asked, _failed} = reap_expected(state, unlisted)

    if unlisted == "ListSandboxes",
      do: kept(%{state | bare: left_names(state)}, asked),
      else: kept(%{state | left: 0, bare: []}, asked)
  end

  # What a reap that could not make `unlisted` (nil when it could list everything)
  # deletes: `{sandboxes deleted, providers asked for, failed}`. A provider the gateway
  # only accepted deleting is reported as left behind, never as gone, and so is the
  # sandbox it went with.
  defp reap_expected(state, unlisted) do
    left = left_names(state)
    held = held(state)

    {swept, asked} =
      case unlisted do
        nil -> {left, held}
        "ListSandboxes" -> {[], held}
        "ListProviders" -> {left, Enum.filter(held, &(&1 in left))}
      end

    kept = if state.stalled, do: asked, else: []
    kinds = %{nil => [], "ListSandboxes" => [:sandboxes], "ListProviders" => [:providers]}

    {Enum.sort(swept -- kept), asked,
     {kinds[unlisted], Enum.sort(for name <- kept, do: {name, {:delete_pending, name}})}}
  end

  # The providers on the gateway that no open review holds.
  defp held(state), do: Enum.uniq((left_names(state) -- state.bare) ++ state.pending)

  # The first reason a thread ends for is the one kept; one that was open had its
  # provider deleted.
  defp ended(state, t, reason) do
    case state.threads[t] do
      {:ended, _} -> state
      nil -> put_in(state.threads[t], {:ended, reason})
      %{spent: _} -> kept(put_in(state.threads[t], {:ended, reason}), [Review.name(t)])
    end
  end

  # Providers `names` are asked to go: a stalled gateway keeps them, one that deletes
  # again does not.
  defp kept(%{stalled: true} = state, names),
    do: %{state | pending: Enum.sort(Enum.uniq(state.pending ++ names))}

  defp kept(state, names), do: %{state | pending: state.pending -- names}

  defp left_names(state), do: for(n <- 0..(state.left - 1)//1, do: "review-left-#{n}")

  defp open?(state, t), do: match?(%{spent: _}, state.threads[t])

  defp theirs?(state, t, owner), do: Map.get(state.owners, t, owner) != owner
  defp claimed(state, t, owner), do: %{state | owners: Map.put_new(state.owners, t, owner)}

  def postcondition(state, call, observed) do
    after_ = model(state, call)
    open = for {t, %{spent: _}} <- after_.threads, do: t
    names = Enum.sort(for t <- open, do: Review.name(t))
    ends = for {t, {:ended, reason}} <- after_.threads, into: %{}, do: {t, reason}

    result_ok(state, call, observed.result) and observed.missing == [] and
      observed.bound == Enum.sort(open) and observed.tokens == Enum.sort(open) and
      observed.ended == ends and observed.owners == after_.owners and
      observed.sandboxes == Enum.sort(names ++ observed.left ++ observed.others) and
      observed.providers ==
        Enum.sort(Enum.uniq(names ++ (observed.left -- after_.bare) ++ after_.pending))
  end

  defp result_ok(state, {:call, _, :open, [t, owner, _lost]}, result) do
    cond do
      theirs?(state, t, owner) -> result == {:error, theirs(t)}
      state.threads[t] == nil -> match?({:ok, %{sandbox: _}}, result)
      true -> result == {:error, "The review was stopped before its sandbox was made."}
    end
  end

  defp result_ok(state, {:call, _, :open_unlimited, [t, owner]}, result) do
    cond do
      theirs?(state, t, owner) ->
        result == {:error, theirs(t)}

      state.threads[t] == nil ->
        match?({:error, "The review sandbox's CPU and memory" <> _}, result)

      true ->
        result == {:error, "The review was stopped before its sandbox was made."}
    end
  end

  defp result_ok(state, {:call, _, :open_lost, [t, owner, _answers, _times]}, result) do
    if theirs?(state, t, owner) or state.threads[t] != nil,
      do: result_ok(state, {:call, __MODULE__, :open_unlimited, [t, owner]}, result),
      else: match?({:error, %{"lost" => true}}, result)
  end

  defp result_ok(state, {:call, _, :close, [t, _reason, owner]}, result),
    do: result == if(theirs?(state, t, owner), do: {:error, theirs(t)}, else: :ok)

  defp result_ok(state, {:call, _, :reap, []}, result), do: reap_ok(state, nil, result)

  defp result_ok(state, {:call, _, :reap_unlisted, [method]}, result),
    do: reap_ok(state, method, result)

  # The settled read already says how the count ended the review, if it did.
  defp result_ok(state, {:call, _, :spent, _} = call, result) do
    case model(state, call).threads[elem(call, 3) |> hd()] do
      {:ended, reason} -> result == reason
      _ -> result == nil
    end
  end

  defp result_ok(_state, {:call, _, :open_restarted, _}, result),
    do: result == {:error, "Review sandboxes restarted while this one was made."}

  defp result_ok(_state, _call, result), do: result == :ok

  defp theirs(t), do: "The sandbox of thread #{t} is another plugin's."

  defp reap_ok(state, unlisted, result) do
    case {reap_expected(state, unlisted), result} do
      {{deleted, _, {[], []}}, {:ok, names}} ->
        Enum.sort(names) == deleted

      {{deleted, _, {kinds, kept}}, {:error, {:not_deleted, names, failed}}} ->
        {listings, rest} = Enum.split_with(failed, fn {name, _} -> is_atom(name) end)

        Enum.sort(names) == deleted and Enum.sort(rest) == kept and
          Enum.map(listings, &elem(&1, 0)) == kinds

      _ ->
        false
    end
  end

  # --- commands -------------------------------------------------------------------

  # The gateway answers each of `lost` too late once, having done it, and refuses as
  # many sandbox creates as `lost` has `:busy`, keeping their records (#2543).
  def open(t, owner, lost) do
    g = Process.get(:review_prop).gateway
    {busy, lost} = Enum.split_with(lost, &(&1 == :busy))
    {pieces, lost} = Enum.split_with(lost, &(&1 in [:dropped, :closed, :ended]))
    FakeOpenShell.lose(g, lost)
    FakeOpenShell.busy(g, length(busy))

    FakeOpenShell.answer_pieces(
      g,
      Enum.map(pieces, &if(&1 == :dropped, do: {14, "relay channel dropped"}, else: &1))
    )

    observe(
      fn ->
        try do
          Review.open(Map.put(spec(t), :owner, owner))
        after
          FakeOpenShell.lose(g, [])
          FakeOpenShell.busy(g, 0)
          FakeOpenShell.answer_pieces(g, [])
        end
      end,
      []
    )
  end

  def close(t, reason, owner), do: ending(t, fn -> Review.close(t, reason, owner) end)

  # A close whose sandbox the gateway refuses to delete `times` over, as while an earlier
  # operation on it is under way. Its provider is asked for at the first try, so the end
  # of the deletion is waited on too.
  def close_refused(t, owner, times) do
    FakeOpenShell.refuse_delete(Process.get(:review_prop).gateway, times)

    observe(fn ->
      name = Review.binding(t).sandbox
      {Review.close(t, "stopped", owner), [name, :deletions]}
    end)
  end

  # A close whose deletion still waits to ask the gateway again when the review process
  # restarts: it ends with that process, and the new one's reconcile takes the sandbox.
  def close_restarted(t, owner) do
    %{gateway: g} = Process.get(:review_prop)
    review = Process.whereis(Review)
    name = Review.binding(t).sandbox
    drop_notices()
    FakeOpenShell.refuse_delete(g, 1)
    # Past the wait for its end below.
    Application.put_env(:hal_c2, :openshell_setup_backoff, 10 * @wait)

    refs =
      try do
        :ok = Review.close(t, "stopped", owner)
        true = deleted?(name)
        for task <- FakeOpenShell.tasks_of(review), do: Process.monitor(task)
      after
        Application.put_env(:hal_c2, :openshell_setup_backoff, 0)
        FakeOpenShell.refuse_delete(g, 0)
      end

    deleting = mine()
    forget_left()

    observe(
      fn ->
        HalC2.Prop.restart_service(Review)
        settle()

        if refs != [] and Enum.all?(refs, &ended?/1),
          do: :ok,
          else: {:error, "a deletion outlived its review process"}
      end,
      deleting
    )
  end

  defp ended?(ref) do
    receive do
      {:DOWN, ^ref, :process, _, _} -> true
    after
      @wait -> false
    end
  end

  # An open whose runtime starts the sandbox without CPU and memory limits. A refusal
  # that made the sandbox deletes it and its provider before it answers.
  def open_unlimited(t, owner) do
    :persistent_term.put({__MODULE__, :sandbox}, limits: :none)

    observe(fn ->
      result =
        try do
          Review.open(Map.put(spec(t), :owner, owner))
        after
          :persistent_term.erase({__MODULE__, :sandbox})
        end

      made = match?({:error, "The review sandbox's CPU and memory" <> _}, result)
      {result, if(made, do: [Review.name(t)], else: [])}
    end)
  end

  # An open whose sandbox the gateway loses as the checkout is put in it, answering
  # `answers`, and refuses to delete `times` over.
  def open_lost(t, owner, answers, times) do
    g = Process.get(:review_prop).gateway
    FakeOpenShell.answer_pieces(g, answers)
    FakeOpenShell.refuse_delete(g, times)

    observe(fn ->
      result =
        try do
          Review.open(Map.put(spec(t), :owner, owner))
        after
          FakeOpenShell.answer_pieces(g, [])
          FakeOpenShell.refuse_delete(g, 0)
        end

      {result, if(match?({:error, %{"lost" => true}}, result), do: [Review.name(t)], else: [])}
    end)
  end

  # The caller of an open is killed once the gateway is taking its checkout, as a run
  # stopped at its deadline, or a plugin restarting, kills it. The held command is
  # never let go: its caller is gone.
  def open_ended(t, owner) do
    observe(fn ->
      test = self()
      :persistent_term.put({__MODULE__, :hold}, test)

      # The spec is read here: it is in this process's dictionary.
      spec = Map.put(spec(t), :owner, owner)
      opener = spawn(fn -> send(test, {:open_returned, Review.open(spec)}) end)

      try do
        receive do
          {:checkout_held, _handler} -> :ok
          {:open_returned, result} -> raise "the open of #{t} answered #{inspect(result)}"
        after
          @wait -> raise "the open of #{t} never reached its checkout"
        end
      after
        :persistent_term.erase({__MODULE__, :hold})
      end

      ref = Process.monitor(opener)
      Process.exit(opener, :kill)

      receive do
        {:DOWN, ^ref, :process, _, _} -> :ok
      end

      {:ok, [Review.name(t)]}
    end)
  end

  # An open of `t` answered as far as its broker goes on only once the review process
  # restarted. The restart deletes what `restart/0` does.
  def open_restarted(t, owner) do
    spec = Map.put(spec(t), :owner, owner)
    deleting = mine()
    forget_left()

    observe(
      fn ->
        test = self()
        review = Process.whereis(Review)
        :erlang.trace(review, true, [:receive])
        :sys.suspend(review)
        opener = spawn(fn -> send(test, {:open_returned, Review.open(spec)}) end)

        # The review process answers one of the opener's calls at a time.
        await_call(review, opener, :opening)
        step(review)
        await_call(review, opener, :conn)
        step(review)
        await_call(review, opener, :broker)
        :erlang.suspend_process(opener)
        :sys.resume(review)
        :sys.get_state(review)
        :erlang.trace(review, false, [:receive])
        untraced(review)

        HalC2.Prop.restart_service(Review)
        settle()
        :erlang.resume_process(opener)

        receive do
          {:open_returned, result} ->
            settle()
            result
        after
          @wait -> raise "the open of #{t} never answered"
        end
      end,
      deleting
    )
  end

  # Waits for the suspended review process, traced for receives, to be sent `opener`'s
  # call `name`.
  defp await_call(review, opener, name) do
    receive do
      {:trace, ^review, :receive, {:"$gen_call", {^opener, _}, call}}
      when call == name or (is_tuple(call) and elem(call, 0) == name) ->
        :ok
    after
      @wait -> raise "the opener never called #{inspect(name)}"
    end
  end

  # Lets the suspended review process handle what it was sent already, then suspends it
  # again: both requests are queued behind it.
  defp step(review) do
    send(review, {:system, {self(), make_ref()}, :resume})
    send(review, {:system, {self(), make_ref()}, :suspend})
  end

  # Drops what the trace of `review` and its system replies left in the mailbox.
  defp untraced(review) do
    receive do
      {:trace, ^review, _, _} -> untraced(review)
      {ref, _} when is_reference(ref) -> untraced(review)
    after
      0 -> :ok
    end
  end

  # Run by the gateway for each command: the checkout's first piece waits while a step
  # holds it (`open_ended/2`).
  defp checkout_hold(["sh", "-c", "cat " <> _, "sh", "/review/review.bundle"]) do
    case :persistent_term.get({__MODULE__, :hold}, nil) do
      nil ->
        :ok

      test ->
        :persistent_term.erase({__MODULE__, :hold})
        send(test, {:checkout_held, self()})

        receive do
          :release -> :ok
        end
    end
  end

  defp checkout_hold(_command), do: :ok

  def spent(t, key, n) do
    ending(t, fn ->
      :ok = Review.spent(t, key, n)
      # What a plugin reads as the turn the count came from ends: the count's verdict.
      settled = Review.ended_settled(t)
      flush()
      settled
    end)
  end

  # What the review's timer sends once its lease is up.
  def deadline(t) do
    ending(t, fn ->
      send(Review, {:deadline, t})
      settle()
    end)
  end

  # What the review's timer sends a while after a thread ended.
  def forget(t) do
    observe(
      fn ->
        send(Review, {:forget, t})
        settle()
      end,
      []
    )
  end

  def left_behind do
    %{gateway: g, left: left} = ctx = Process.get(:review_prop)
    name = "review-left-#{length(left)}"

    labels =
      Review.labels("left", System.os_time(:second) + 600)
      |> Map.put(OpenShell.owner_label(), OpenShell.owner())

    FakeOpenShell.put_sandbox(g, name, labels)
    FakeOpenShell.put_provider(g, name, labels)

    Process.put(:review_prop, %{ctx | left: [name | left]})
    observe(fn -> :ok end, [])
  end

  # Another home's review sandbox, past its time, under this MC's environment id.
  def other_home_left do
    %{gateway: g, others: others} = ctx = Process.get(:review_prop)
    name = "review-home-#{length(others)}"

    labels =
      Review.labels("home", System.os_time(:second) - 1)
      |> Map.put(Review.home_label(), "0123456789ab")
      |> Map.put(OpenShell.owner_label(), OpenShell.owner())

    FakeOpenShell.put_sandbox(g, name, labels)
    Process.put(:review_prop, %{ctx | others: [name | others]})
    observe(fn -> :ok end, [])
  end

  def stall(on) do
    FakeOpenShell.provider_deletions(
      Process.get(:review_prop).gateway,
      if(on, do: :accepted, else: :completed)
    )

    observe(fn -> :ok end, [])
  end

  # A reconcile asks for every provider no open review holds to go, and deletes every
  # sandbox of this home no open review holds, one whose provider already went too.
  def reconcile do
    bound = for t <- @threads, b = Review.binding(t), do: b.sandbox
    deleting = Enum.reject(mine(), &(name(&1) in bound))
    forget_left()

    observe(
      fn ->
        Review.reconcile()
        settle()
      end,
      deleting
    )
  end

  def restart do
    deleting = mine()
    forget_left()

    observe(
      fn ->
        HalC2.Prop.restart_service(Review)
        settle()
      end,
      deleting
    )
  end

  # What `hal-c2-service openshell reap` runs, a day on, with every review closed.
  def reap do
    forget_left()
    deleting = providers()

    observe(
      fn ->
        {:ok, conn} = Client.connect()

        try do
          Review.reap(conn, System.os_time(:second) + 86_400)
        after
          Client.disconnect(conn)
        end
      end,
      deleting
    )
  end

  # The same, on a gateway that does not answer `method`: without sandboxes listed the
  # left ones stay, and without providers listed only theirs are asked to go.
  def reap_unlisted(method) do
    %{gateway: g, left: left} = Process.get(:review_prop)

    deleting =
      if method == "ListSandboxes" do
        providers()
      else
        forget_left()
        Enum.filter(providers(), &(&1 in left))
      end

    observe(
      fn ->
        {:ok, conn} = Client.connect()
        FakeOpenShell.failing(g, [method])

        try do
          Review.reap(conn, System.os_time(:second) + 86_400)
        after
          FakeOpenShell.failing(g, [])
          Client.disconnect(conn)
        end
      end,
      deleting
    )
  end

  # Every provider on the gateway is this home's: other homes leave only sandboxes.
  defp providers, do: Map.keys(FakeOpenShell.providers(Process.get(:review_prop).gateway))

  # What deleting all of this home's sandboxes and providers on the gateway waits on:
  # each provider, and each sandbox whose provider already went (`{:sandbox, name}`),
  # as no provider deletion follows it.
  defp mine do
    settle()
    ctx = Process.get(:review_prop)
    providers = providers()
    bare = Map.keys(FakeOpenShell.sandboxes(ctx.gateway)) -- (ctx.others ++ providers)
    providers ++ for(name <- bare, do: {:sandbox, name})
  end

  defp name({:sandbox, name}), do: name
  defp name(name), do: name

  # A thread open before `fun` and not after has its sandbox deleted.
  defp ending(t, fun) do
    before = Review.binding(t)

    observe(fn ->
      result = fun.()
      {result, if(before && !Review.binding(t), do: [before.sandbox], else: [])}
    end)
  end

  defp observe(fun, deleting), do: observe(fn -> {fun.(), deleting} end)

  # What `fun` returned, the deletions it started (awaited), and what the review
  # process and the gateway hold after.
  defp observe(fun) do
    drop_notices()
    {result, deleting} = fun.()
    %{gateway: g, left: left, others: others} = Process.get(:review_prop)

    %{
      result: result,
      missing: Enum.reject(deleting, &deleted?/1),
      bound: Enum.sort(for t <- @threads, Review.binding(t), do: t),
      tokens: Enum.sort(for t <- @threads, :ets.lookup(Broker, {:thread, t}) != [], do: t),
      ended: for(t <- @threads, reason = Review.ended(t), into: %{}, do: {t, reason}),
      owners: for(t <- @threads, owner = Review.opener(t), into: %{}, do: {t, owner}),
      left: left,
      others: others,
      sandboxes: Enum.sort(Map.keys(FakeOpenShell.sandboxes(g))),
      providers: Enum.sort(Map.keys(FakeOpenShell.providers(g)))
    }
  end

  defp forget_left do
    ctx = Process.get(:review_prop)
    Process.put(:review_prop, %{ctx | left: []})
    ctx.left
  end

  # Drops the deletions told before a step: names are used again, and an open tried
  # again, or a deletion asked for more than once, tells of more than a step waits on.
  # The step would take one for its own and look at the gateway too early.
  defp drop_notices do
    settle()
    Process.put(:review_prop, %{Process.get(:review_prop) | deleted: [], swept: []})
  end

  # Every deletion the review process has under way ended, whatever it asked for. Waited
  # on after a notice of the deletion, by when its task is there to find.
  defp deleted?(:deletions) do
    refs = for task <- FakeOpenShell.tasks_of(Process.whereis(Review)), do: Process.monitor(task)
    Enum.all?(refs, &ended?/1)
  end

  # A sandbox without a provider is gone once its deletion is told.
  defp deleted?({:sandbox, name}) do
    ctx = Process.get(:review_prop)

    if name in ctx.swept do
      Process.put(:review_prop, %{ctx | swept: List.delete(ctx.swept, name)})
      true
    else
      receive do
        {:openshell_request, "DeleteSandbox", %{name: ^name}} -> gone(name)
      after
        @wait -> false
      end
    end
  end

  # A deletion's provider goes after its sandbox, so once it is asked for the sandbox
  # is gone.
  defp deleted?(name) do
    ctx = Process.get(:review_prop)

    if name in ctx.deleted do
      Process.put(:review_prop, %{ctx | deleted: List.delete(ctx.deleted, name)})
      true
    else
      receive do
        {:openshell_request, "DeleteProvider", %{name: ^name}} -> gone(name)
      after
        @wait -> false
      end
    end
  end

  # Waits for what the review process was sent, and drops the gateway's other news
  # but deletions, which a later step may wait on.
  defp settle do
    :sys.get_state(Review)
    flush()
  end

  defp flush do
    receive do
      {:openshell_request, "DeleteProvider", %{name: name}} ->
        gone(name)
        ctx = Process.get(:review_prop)
        Process.put(:review_prop, %{ctx | deleted: [name | ctx.deleted]})
        flush()

      {:openshell_request, "DeleteSandbox", %{name: name}} ->
        ctx = Process.get(:review_prop)
        Process.put(:review_prop, %{ctx | swept: [name | ctx.swept]})
        flush()

      {:openshell_request, _, _} ->
        flush()
    after
      0 -> :ok
    end
  end

  # The fake keeps a sandbox's directory; a deleted sandbox's files go with it.
  defp gone(name) do
    File.rm_rf!(Path.join(Process.get(:review_prop).roots, name))
    true
  end

  defp discard do
    receive do
      _ -> discard()
    end
  end

  defp spec(t) do
    repo = Process.get(:review_prop).repo

    %{
      thread_id: t,
      instance: "codex",
      clone: repo.dir,
      head_ref: "refs/hal-c2/code-review/1/head",
      base_ref: "refs/hal-c2/code-review/1/base",
      head: repo.head,
      merge_base: repo.base,
      review: "acme/api#1",
      tool: "code_review_report",
      minutes: 10,
      tokens: @budget
    }
  end

  defp repo!(home) do
    repo = Path.join(home, "clone")
    File.mkdir_p!(repo)
    git!(repo, ["init", "-q", "-b", "main"])
    File.write!(Path.join(repo, "README.md"), "# api\n")
    git!(repo, ["add", "."])
    git!(repo, ["commit", "-q", "-m", "Start"])
    base = git!(repo, ["rev-parse", "HEAD"])
    File.write!(Path.join(repo, "change.txt"), "change\n")
    git!(repo, ["add", "."])
    git!(repo, ["commit", "-q", "-m", "Change"])
    head = git!(repo, ["rev-parse", "HEAD"])
    git!(repo, ["update-ref", "refs/hal-c2/code-review/1/head", head])
    git!(repo, ["update-ref", "refs/hal-c2/code-review/1/base", base])
    %{dir: repo, head: head, base: base}
  end

  defp git!(dir, args) do
    config = ~w(-c user.name=Test -c user.email=test@example.com -c commit.gpgsign=false)
    {out, 0} = System.cmd("git", config ++ args, cd: dir, stderr_to_stdout: true)
    String.trim(out)
  end
end

defmodule HalC2.SecretRequestsPropTest do
  @moduledoc """
  The cards an agent asks for secrets on (`HalC2.Orchestration.SecretRequests`) and the
  private files the answers go to (`HalC2.SecretFiles`), against a model of both: for each
  thing asked for, whether its card is open, was closed by the user in the turn that is
  running, or was saved and how long ago; and every file there should be, with its age and
  value. Clients answer, alone or two at once, or while another closes the card, early or
  late; the agent asks again, or hands over what the user pasted; turns end and begin;
  hours pass; and the MC restarts, alone or with the recovery that ends cut-off turns.
  The user types the value or answers with a secret provider reference, which the MC reads
  once through a fake `op` that may hold it, not hold it, or be locked, when the client may
  use the terminal and not only answer cards.

  The promises: a request joins its open card or gets the file it was saved to, and only
  then a new card; the first close wins, and a later answer is refused; an answer is in
  exactly one file, exact and owner-only, and in none when it was refused; no file is
  usable past 24 hours, nor there after a sweep or a restart; a reference that cannot be
  read leaves the card as it was; one from a client that may not have it read never
  reaches the provider; and no value, saved or refused, nor any reference, is anywhere in
  the MC's home but in its file, nor in its log.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  import Bitwise
  import ExUnit.CaptureLog

  alias HalC2.{Orchestration, SecretFiles, StreamState, Streams}
  alias HalC2.Orchestration.{Entities, Recovery, SecretRequests, TurnWriter}
  alias HalC2.Test.{FakeOp, KeptValues}

  @moduletag timeout: :infinity

  @thread "t-secret"
  @labels ["Token", "PIN"]
  @day 24

  # The secret provider a reference answer names, and the two references: one the fake
  # vault may hold, one it never does. Both say "sesame", as the values do: a refusal, the
  # log and the home hold neither.
  @provider %{
    "kind" => "one_password",
    "label" => "Work",
    "config" => %{"account" => "team.1password.com"}
  }
  @held "op://sesame/forge/token"
  @absent "op://sesame/forge/absent"

  # The fake `op` goes on the PATH once for the module: `World.put_env/2` needs `on_exit`,
  # which a case running in a process of PropEr's own has not. Its vault sits outside every
  # scratch home, so a value it holds is not one the home kept.
  setup_all do
    op = op_dir()
    File.rm_rf!(op)
    FakeOp.install(op)
    on_exit(fn -> File.rm_rf!(op) end)
    :ok
  end

  defp op_dir, do: Path.join(System.tmp_dir!(), "hal-c2-secret-requests-prop-#{System.pid()}")

  # Accepts every effect and runs none.
  defmodule EffectsStub do
    use GenServer

    def start_link(_),
      do: GenServer.start_link(__MODULE__, nil, name: HalC2.Orchestration.Effects)

    @impl true
    def init(nil), do: {:ok, nil}
    @impl true
    def handle_call(_request, _from, state), do: {:reply, :ok, state}
  end

  property "a secret is in one private file for a day, and nowhere else",
    numtests: HalC2.Prop.numtests(60),
    max_size: 40 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            home = start()

            {{history, state, result}, log} =
              with_log(fn -> run_commands(__MODULE__, cmds) end)

            # Each value a case makes says "sesame"; what the cards say is found, so the
            # search does look where one would be.
            leaked = KeptValues.places(home, "sesame", [SecretFiles.root()])
            searched? = opened?(history) == (KeptValues.places(home, "asked by the prop") != [])
            HalC2.Prop.stop_services()

            (result == :ok and leaked == [] and searched? and not (log =~ "sesame"))
            |> when_fail(
              IO.puts([
                HalC2.Prop.report(cmds, history, state, result),
                "\nleaked: #{inspect(leaked)}, in the log: #{log =~ "sesame"}, searched: #{searched?}"
              ])
            )
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  defp opened?(history), do: Enum.any?(history, &match?({_state, {:waiting, _}}, &1))

  defp start do
    home = HalC2.Prop.scratch_home("secret-requests")

    HalC2.Prop.start_services([
      {HalC2.Store, path: HalC2.Store.home_path()},
      Streams,
      HalC2.Settings,
      {Registry, keys: :duplicate, name: Orchestration.Delegation.Waits},
      EffectsStub,
      SecretFiles
    ])

    thread =
      Entities.thread(
        %{"threadId" => @thread, "projectId" => "p", "modelSelection" => %{}},
        Entities.now()
      )

    {:ok, _} =
      Streams.commit(@thread, :thread, [Orchestration.create("thread", @thread, thread)])

    # Each case gets a home, so the provider is written again; the vault starts empty.
    HalC2.Settings.update(&Map.put(&1, "secretProviders", %{"work" => @provider}))
    op = op_dir()
    File.write!(Path.join(op, "vault"), "")
    File.rm_rf!(Path.join(op, "calls.log"))
    FakeOp.unlock(op)

    home
  end

  # --- model ------------------------------------------------------------------

  # turn: the running turn's number, nil between turns; turns: how many there were.
  # cards: label => :none | :open | {:closed, turn} | {:saved, file number}.
  # files: number => {value, age in hours}, with those due that no sweep has met.
  def initial_state, do: %{turn: nil, turns: 0, cards: %{}, files: %{}, made: 0}

  def command(state) do
    open = for {label, :open} <- state.cards, do: label

    frequency(
      # Each way a reference is refused is one an open card meets in a run of any length.
      [
        {6, {:call, __MODULE__, :ask, [label()]}},
        {6, {:call, __MODULE__, :answer, [label(), value()]}},
        {2, {:call, __MODULE__, :answer_twice, [label(), value(), value()]}},
        {2, {:call, __MODULE__, :answer_and_dismiss, [label(), value()]}},
        {2, {:call, __MODULE__, :dismiss, [label()]}},
        {2, {:call, __MODULE__, :refused, [label(), unusable()]}},
        {3, {:call, __MODULE__, :answer_reference, [label(), vault_value(), readable()]}},
        {2, {:call, __MODULE__, :paste, [value()]}},
        {3, {:call, __MODULE__, :pass, [oneof([1, 12, 23, 24, 30])]}},
        {1, {:call, __MODULE__, :sweep, []}},
        {2, {:call, __MODULE__, :restart, []}}
      ] ++
        if(state.turn,
          do: [
            {2, {:call, __MODULE__, :end_turn, [state.turn]}},
            {2, {:call, __MODULE__, :finish_turn, [state.turn]}},
            {1, {:call, __MODULE__, :cut_off, [state.turn]}}
          ],
          else: [{8, {:call, __MODULE__, :new_turn, [state.turns + 1]}}]
        ) ++
        if(open == [],
          do: [],
          else: [
            {10, {:call, __MODULE__, :answer_reference, [oneof(open), vault_value(), readable()]}}
          ]
        )
    )
  end

  defp label, do: oneof(@labels)

  # Spaces, quotes and newlines are part of a value.
  defp value do
    let(
      {n, tail} <- {non_neg_integer(), oneof(["", " ", "\n", " \"q\" ", "\r\n\tþ\n"])},
      do: "sesame-#{n}#{tail}"
    )
  end

  defp unusable, do: oneof([:blank, :long, :two, :file])

  # A value the fake vault can hold: its file is lines of "<reference>\t<value>", so a
  # newline or a tab would be the end of the value rather than part of it.
  defp vault_value do
    let(
      {n, tail} <- {non_neg_integer(), oneof(["", " ", " \"q\" ", "þ"])},
      do: "sesame-#{n}#{tail}"
    )
  end

  # Whether the reference the user answers with can be read: held by the vault, not held,
  # the account locked, named against a provider this MC does not have, or held but sent by
  # a client that may only answer cards.
  defp readable, do: oneof([:held, :absent, :locked, :gone, :card_only])

  # Shrinking may drop the turn a command was made in.
  def precondition(state, {:call, _, fun, [turn]})
      when fun in [:end_turn, :finish_turn, :cut_off],
      do: state.turn == turn

  def precondition(state, {:call, _, :new_turn, [turn]}),
    do: state.turn == nil and turn == state.turns + 1

  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, :ask, [label]}) do
    if asked(state, label) == :opens, do: card(state, label, :open), else: state
  end

  def next_state(state, _result, {:call, _, :answer, [label, value]}),
    do: save(state, label, value)

  # Only a reference the vault holds, read here and now, reaches a file.
  def next_state(state, _result, {:call, _, :answer_reference, [label, value, :held]}),
    do: save(state, label, value)

  def next_state(state, _result, {:call, _, :answer_reference, [_label, _value, _how]}),
    do: state

  # Which of the two won is the result's to say. While the commands are made there is none,
  # and nothing they need depends on it.
  def next_state(state, result, {:call, _, :answer_twice, [label, a, b]}),
    do: save(state, label, if(match?({:ok, _}, result), do: a, else: b))

  def next_state(state, result, {:call, _, :answer_and_dismiss, [label, value]}) do
    if match?({:late, :ok}, result), do: save(state, label, value), else: close(state, label)
  end

  def next_state(state, _result, {:call, _, :dismiss, [label]}), do: close(state, label)

  def next_state(state, _result, {:call, _, :paste, [value]}), do: file(state, value)

  def next_state(state, _result, {:call, _, :pass, [hours]}),
    do: %{state | files: Map.new(state.files, fn {n, {v, age}} -> {n, {v, age + hours}} end)}

  def next_state(state, _result, {:call, _, fun, []}) when fun in [:sweep, :restart],
    do: swept(state)

  def next_state(state, _result, {:call, _, fun, [_]}) when fun in [:end_turn, :finish_turn],
    do: ended(state)

  def next_state(state, _result, {:call, _, :cut_off, [_]}), do: state |> ended() |> swept()

  def next_state(state, _result, {:call, _, :new_turn, [turn]}),
    do: %{state | turn: turn, turns: turn}

  def next_state(state, _result, _call), do: state

  defp card(state, label, card), do: put_in(state.cards[label], card)

  defp close(state, label) do
    if state.cards[label] == :open,
      do: card(state, label, {:closed, state.turn}),
      else: state
  end

  defp save(state, label, value) do
    if state.cards[label] == :open do
      state = file(state, value)
      card(state, label, {:saved, state.made})
    else
      state
    end
  end

  defp file(state, value) do
    made = state.made + 1
    %{state | made: made, files: Map.put(state.files, made, {value, 0})}
  end

  defp swept(state),
    do: %{state | files: Map.reject(state.files, fn {_n, {_v, age}} -> age >= @day end)}

  defp ended(state) do
    closed = Enum.reduce(Map.keys(state.cards), state, &close(&2, &1))
    %{closed | turn: nil}
  end

  # What asking for `label` finds: the model of `SecretRequests.ask/2`.
  defp asked(state, label) do
    case state.cards[label] do
      :open ->
        :open

      {:saved, n} when is_map_key(state.files, n) ->
        {value, age} = state.files[n]
        if age < @day, do: {:saved, value}, else: fresh(state)

      {:closed, turn} when turn == state.turn and turn != nil ->
        :declined

      _ ->
        fresh(state)
    end
  end

  defp fresh(%{turn: nil}), do: :refused
  defp fresh(_state), do: :opens

  def postcondition(state, {:call, _, :ask, [label]}, result) do
    case {asked(state, label), result} do
      {expected, {:waiting, _id}} -> expected in [:open, :opens]
      {{:saved, value}, {:saved, %{"path" => path}}} -> holds?(path, value)
      {:declined, :declined} -> true
      {:refused, {:error, _}} -> true
      _ -> false
    end and on_disk?(state) and one_card?(label)
  end

  def postcondition(state, {:call, _, :answer, [label, value]}, result) do
    if state.cards[label] == :open,
      do: result == :ok and on_disk?(save(state, label, value)),
      else: refused?(result) and on_disk?(state)
  end

  def postcondition(state, {:call, _, :answer_twice, [label, a, b]}, result) do
    case {state.cards[label], result} do
      {:open, {:ok, late}} -> refused?(late) and on_disk?(save(state, label, a))
      {:open, {late, :ok}} -> refused?(late) and on_disk?(save(state, label, b))
      {:open, _} -> false
      {_, {one, two}} -> refused?(one) and refused?(two) and on_disk?(state)
    end
  end

  def postcondition(state, {:call, _, :answer_and_dismiss, [label, value]}, result) do
    case {state.cards[label], result} do
      {:open, {:ok, late}} -> refused?(late) and on_disk?(state)
      {:open, {:late, :ok}} -> on_disk?(save(state, label, value))
      {:open, _} -> false
      {_, {:late, late}} -> refused?(late) and on_disk?(state)
      _ -> false
    end
  end

  def postcondition(state, {:call, _, :dismiss, [label]}, result),
    do:
      on_disk?(state) and
        if(state.cards[label] == :open, do: result == :ok, else: result == :late)

  def postcondition(state, {:call, _, :answer_reference, [label, value, :held]}, result) do
    if state.cards[label] == :open,
      do: result == :ok and on_disk?(save(state, label, value)),
      else: refused?(result) and on_disk?(state)
  end

  # Refused before anything looks at the card or the vault.
  def postcondition(state, {:call, _, :answer_reference, [label, _value, :card_only]}, result) do
    match?({:forbidden, "terminal:operate", 0}, result) and on_disk?(state) and
      open?(label) == (state.cards[label] == :open)
  end

  # A reference that cannot be read says so and leaves the card to try again or type it.
  def postcondition(state, {:call, _, :answer_reference, [label, _value, _how]}, result),
    do: refused?(result) and on_disk?(state) and open?(label) == (state.cards[label] == :open)

  # The card is left as it was, for the user to try again.
  def postcondition(state, {:call, _, :refused, [label, _how]}, result),
    do: refused?(result) and on_disk?(state) and open?(label) == (state.cards[label] == :open)

  def postcondition(state, {:call, _, :paste, [value]}, {:ok, %{path: path}}),
    do: holds?(path, value) and on_disk?(file(state, value))

  def postcondition(state, {:call, _, fun, _} = call, result)
      when fun in [:pass, :sweep, :restart, :end_turn, :finish_turn, :cut_off, :new_turn],
      do: result == :ok and on_disk?(next_state(state, result, call))

  def postcondition(_state, _call, _result), do: false

  defp refused?({:error, message}), do: not (inspect(message) =~ "sesame")
  defp refused?(_result), do: false

  defp holds?(path, value),
    do: File.read!(path) == value and (File.stat!(path).mode &&& 0o777) == 0o600

  # The files are those of the model and no other.
  defp on_disk?(state) do
    names = names()

    Enum.sort(Enum.map(names, &File.read!(path(&1)))) ==
      Enum.sort(for {_n, {value, _age}} <- state.files, do: value)
  end

  defp one_card?(label),
    do: Enum.count(cards(label), &(&1["status"] == "pending")) <= 1

  defp open?(label), do: Enum.any?(cards(label), &(&1["status"] == "pending"))

  # --- commands ---------------------------------------------------------------

  def ask(label) do
    SecretRequests.ask(@thread, %{
      "delivery" => "file",
      "label" => label,
      "reason" => "asked by the prop"
    })
  end

  def answer(label, value), do: respond(newest(label), %{"answers" => %{"secret" => value}})

  # Both clients saw the card as it was before either answered.
  def answer_twice(label, a, b) do
    request = newest(label)
    [a, b] = Enum.map([a, b], &Task.async(fn -> respond(request, answers(&1)) end))
    {Task.await(a), Task.await(b)}
  end

  # The user keeps the secret in a secret provider and answers with its reference: the MC
  # reads it once, and what it reads goes to the file a typed value would.
  def answer_reference(label, value, :card_only) do
    op = op_dir()
    FakeOp.hold(op, @held, value)
    reads = length(FakeOp.calls(op))
    {:push, _hello, state} = HalC2.Web.Socket.init([])

    frame =
      JSON.encode!(%{
        "t" => "rpc",
        "id" => 1,
        "environment" => "e",
        "method" => "orchestration.dispatchCommand",
        "payload" => %{
          "type" => "runtime-request.respond",
          "threadId" => @thread,
          "requestId" => (newest(label) || %{"id" => "none"})["id"],
          "answers" => %{"secret" => %{"provider" => "work", "reference" => @held}}
        }
      })

    scopes = ~w(orchestration:read orchestration:operate)
    {:ok, _} = HalC2.Web.Socket.handle_in({frame, [opcode: :text]}, %{state | scopes: scopes})

    receive do
      {:rpc_reply, 1, {:error, %{"requiredPermission" => scope}}} ->
        {:forbidden, scope, length(FakeOp.calls(op)) - reads}

      {:rpc_reply, 1, other} ->
        other
    after
      10_000 -> :no_reply
    end
  end

  def answer_reference(label, value, how) do
    op = op_dir()
    if how == :held, do: FakeOp.hold(op, @held, value)
    if how == :locked, do: FakeOp.lock(op)

    reference = %{
      "provider" => if(how == :gone, do: "nowhere", else: "work"),
      "reference" => if(how == :absent, do: @absent, else: @held)
    }

    try do
      respond(newest(label), %{"answers" => %{"secret" => reference}})
    after
      FakeOp.unlock(op)
    end
  end

  def answer_and_dismiss(label, value) do
    request = newest(label)
    answered = Task.async(fn -> respond(request, answers(value)) end)
    closed = Task.async(fn -> close_card(request) end)
    {Task.await(closed), Task.await(answered)}
  end

  def dismiss(label), do: close_card(newest(label))

  def refused(label, how) do
    respond(
      newest(label),
      case how do
        :blank -> answers(" \n")
        :long -> answers(String.duplicate("sesame", 11_000))
        :two -> answers(["sesame-1", "sesame-2"])
        :file -> Map.put(answers("sesame"), "attachmentsByQuestionId", %{"secret" => [%{}]})
      end
    )
  end

  def paste(value), do: SecretRequests.save(value)

  # The clock cannot be moved, so what it is measured against moves back: a file's name,
  # and the record that names it.
  def pass(hours) do
    moved =
      Map.new(names(), fn name ->
        [made, random] = String.split(name, "-")
        earlier = "#{String.to_integer(made) - :timer.hours(hours)}-#{random}"
        File.rename!(path(name), path(earlier))
        {path(name), path(earlier)}
      end)

    Streams.transact(@thread, :thread, fn state ->
      changes =
        for %{"id" => id, "secret" => %{"path" => path}} <- cards(state),
            Map.has_key?(moved, path),
            do:
              Orchestration.upsert(
                state,
                "runtime-request",
                id,
                &put_in(&1, ["secret", "path"], moved[path])
              )

      {changes, :ok}
    end)
  end

  # What the process does on its timer.
  def sweep do
    send(SecretFiles, :sweep)
    :sys.get_state(SecretFiles)
    :ok
  end

  # The MC's processes stopped and started, its turn's provider kept by its host.
  def restart do
    for id <- [SecretFiles, EffectsStub, Streams, HalC2.Store], do: HalC2.Prop.stop_service(id)
    for id <- [HalC2.Store, Streams, EffectsStub, SecretFiles], do: HalC2.Prop.start_service(id)
    :sys.get_state(SecretFiles)
    :ok
  end

  # A restart that took the turn's provider with it.
  def cut_off(_turn) do
    restart()
    Recovery.settle(@thread)
    :ok
  end

  def end_turn(turn) do
    TurnWriter.abandon(@thread, "run-#{turn}", "interrupted", nil)
    :ok
  end

  # As its provider reports the end.
  def finish_turn(turn) do
    state = %{thread_id: @thread, turn: %{ids: ids(turn), cwd: nil, run_ordinal: turn}}
    TurnWriter.finish(state, "completed", nil)
  end

  defp ids(turn) do
    run = "run-#{turn}"

    %{
      thread: @thread,
      run: run,
      root_node: "node:" <> run,
      provider_thread: "provider-thread:codex:" <> @thread,
      attempt: "attempt:" <> run,
      message: "message:" <> run
    }
  end

  def new_turn(turn) do
    ids = %{run: run} = ids(turn)
    at = Entities.now()
    running = %{"status" => "running", "startedAt" => at}

    {:ok, _} =
      Streams.commit(@thread, :thread, [
        Orchestration.create("run", run, Map.merge(Entities.run(ids, turn, %{}, at), running)),
        Orchestration.create("run-attempt", ids.attempt, Entities.attempt(ids)),
        Orchestration.create(
          "node",
          ids.root_node,
          Entities.node(ids, ids.root_node, "root_turn", "running", at)
        )
      ])

    :ok
  end

  defp answers(value), do: %{"answers" => %{"secret" => value}}

  defp respond(request, fields) do
    command = %{
      "type" => "runtime-request.respond",
      "threadId" => @thread,
      "requestId" => request["id"]
    }

    # A card nobody asked for yet: a client has none to answer.
    if request == nil do
      {:error, "none"}
    else
      with {:ok, _} <- Orchestration.dispatch(Map.merge(command, fields)), do: :ok
    end
  end

  defp close_card(nil), do: :late

  defp close_card(request) do
    case Orchestration.dispatch(%{
           "type" => "thread.user-input.dismiss",
           "threadId" => @thread,
           "requestId" => request["id"]
         }) do
      {:ok, _} -> :ok
      {:error, _} -> :late
    end
  end

  defp newest(label), do: List.last(cards(label))

  defp cards(label) when is_binary(label),
    do: Enum.filter(cards(Streams.state(@thread)), &(&1["secret"]["label"] == label))

  defp cards(state), do: Enum.to_list(StreamState.all(state, "runtime-request"))

  defp names do
    case File.ls(SecretFiles.root()) do
      {:ok, names} -> names
      {:error, :enoent} -> []
    end
  end

  defp path(name), do: Path.join(SecretFiles.root(), name)
end

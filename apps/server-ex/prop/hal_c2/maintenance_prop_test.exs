for file <- ~w(schedule report runs after_report),
    do: Code.require_file("../../../../plugins/maintenance/mc/#{file}.ex", __DIR__)

defmodule HalC2.MaintenancePropTest do
  @moduledoc """
  The maintenance plugin's pure parts (`plugins/maintenance/mc`):

  - a state machine model of how one run moves (`HalC2Plugins.Maintenance.Runs`):
    reporting, its turn ending, cancelling, dismissing, claiming it for its pull
    request, publishing or failing to (over uncommitted work or not), and the server
    starting again. After every
    step the run's status is the model's, it holds its repository exactly while it
    runs or waits on the user, it reports only once, while running or after a turn
    ended unreported, and again from its pull request's refusal over uncommitted work
    until that opens, whatever failed or restarted in between, a turn stopped at a usage
    limit leaves it running, a dismissed run is never published, the commit kept with
    its report is the last kept report's, and a run has finished exactly when its status
    says its turn is over;
  - what the pull request says of its report, against a real repository: whatever is
    committed, merged, amended or reset between a report, another one and publishing, it
    names the commits after the last report, or says the branch was rewritten, or that
    HAL-C2 cannot tell, and says nothing exactly when the branch is where it was;
  - the schedule's laws: a slot is at or before now and the next one after it, one
    period apart, a run is due only for a slot later than the one handled, a plan
    starts no more due repositories than there is room for, keeping the rest due for
    a later plan, settings round-trip with the shipped flow's `trigger.schedule`
    node config (including string weekdays written by the inspector), and non-local
    or malformed slot stamps are never due and heal on plan;
  - redaction: a redacted text keeps no token it was given and redacting again
    changes nothing.

  The plugin process, the agent and GitHub are covered by
  `features/source-control/maintenance.feature`.
  """
  use ExUnit.Case, async: true
  use PropCheck
  use PropCheck.StateM

  alias HalC2Plugins.Maintenance.{AfterReport, Report, Runs, Schedule}

  @finished ~w(done kept waiting failed cancelled skipped published)

  # --- one run, as a state machine -------------------------------------------------------

  property "a run moves as the model says", numtests: HalC2.Prop.numtests(200) do
    forall mode <- elements(~w(fix report)) do
      forall cmds <- commands(__MODULE__, initial_state(mode)) do
        Process.put(:run, start(mode))
        {history, state, result} = run_commands(__MODULE__, cmds)

        (result == :ok)
        |> when_fail(
          IO.puts("""
          History: #{inspect(history, pretty: true)}
          State: #{inspect(state, pretty: true)}
          Result: #{inspect(result, pretty: true)}
          """)
        )
        |> aggregate(command_names(cmds))
      end
    end
  end

  defp start(mode),
    do: %{"id" => "r1", "status" => "running", "mode" => mode, "categories" => ["deps"]}

  def initial_state(mode \\ "fix"),
    do: %{
      status: "running",
      mode: mode,
      dismissed: false,
      url: nil,
      unreported: false,
      uncommitted: false,
      commit: nil
    }

  # Weighted towards the step a run in each status takes next, so that sequences
  # reach a second and third try at its pull request.
  def command(state) do
    frequency(
      for {name, args} <- [
            report: [
              integer(0, 2),
              elements(~w(local draft automatic)),
              elements([nil, "one", "two"])
            ],
            turn_ends: [elements([nil, "usage_limit", "provider"])],
            cancel: [],
            dismiss: [],
            claim: [],
            published: [],
            publish_failed: [boolean()],
            revive: []
          ],
          do: {if(name in likely(state), do: 8, else: 1), {:call, __MODULE__, name, args}}
    )
  end

  defp likely(%{status: "running"}), do: [:report]
  defp likely(%{status: "waiting", uncommitted: true}), do: [:report, :claim]
  defp likely(%{status: status}) when status in ~w(waiting kept), do: [:claim]
  defp likely(%{status: "publishing"}), do: [:publish_failed, :revive]
  defp likely(_state), do: []

  def precondition(_state, _call), do: true

  def report(applied, publishing, commit),
    do: step(&Runs.reported(&1, %{"summary" => "s"}, applied, "body", publishing, commit))

  def turn_ends(class), do: step(&Runs.finished(&1, "stopped", class))
  def cancel, do: step(&Runs.cancel/1)
  def dismiss, do: step(&Runs.dismiss/1)
  def claim, do: step(&Runs.claim/1)
  def published, do: step(&Runs.published(&1, "https://github.com/acme/api/pull/1"))

  def publish_failed(uncommitted),
    do: step(&Runs.publish_failed(&1, "refused", uncommitted))

  def revive, do: step(&{:ok, Runs.revive(&1)})

  # Applies a step to the run, keeping the run it was on a refusal, and answers
  # whether it was accepted and the run after it.
  defp step(fun) do
    run = Process.get(:run)

    case fun.(run) do
      {:ok, next} ->
        Process.put(:run, next)
        {:ok, next}

      {:error, message} when is_binary(message) ->
        {:error, run}
    end
  end

  def next_state(state, _result, {:call, _, name, args}) do
    case accepts(state, name, args) do
      {:ok, next} -> next
      :refused -> state
    end
  end

  def postcondition(state, {:call, _, name, args}, {verdict, run}) do
    expected = accepts(state, name, args)

    accepted? =
      case expected do
        {:ok, _} -> verdict == :ok
        :refused -> verdict == :error
      end

    model = if match?({:ok, _}, expected), do: elem(expected, 1), else: state

    accepted? and run["status"] == model.status and
      run["dismissed"] == true == model.dismissed and
      run["prUrl"] == model.url and
      Runs.holding?(run) ==
        (model.status in ~w(running waiting publishing) and not model.dismissed) and
      Runs.working?(run) == (model.status == "running") and
      run["unreported"] == true == model.unreported and
      run["reportCommit"] == model.commit and
      Runs.reportable(run) == :ok == reportable?(model) and
      Map.has_key?(run, "finishedAt") == (model.status != "running")
  end

  defp reportable?(model),
    do:
      model.status == "running" or
        (model.status == "failed" and model.unreported and not model.dismissed) or
        (model.status == "waiting" and model.uncommitted and not model.dismissed)

  # The model: what each step does to a run in each status, written as a table
  # rather than as `Runs` matches its arguments.
  defp accepts(s, :report, [applied, publishing, commit]) do
    if reportable?(s) do
      s = reported(s, applied, publishing)
      {:ok, %{s | unreported: false, uncommitted: false, commit: commit}}
    else
      :refused
    end
  end

  defp accepts(%{status: "running"} = s, :turn_ends, ["usage_limit"]), do: {:ok, s}

  defp accepts(%{status: "running"} = s, :turn_ends, _),
    do: {:ok, %{s | status: "failed", unreported: true}}

  defp accepts(s, :turn_ends, _), do: {:ok, s}
  defp accepts(%{status: "running"} = s, :cancel, _), do: {:ok, %{s | status: "cancelled"}}

  defp accepts(%{status: status} = s, :dismiss, _) when status in @finished,
    do: {:ok, %{s | dismissed: true}}

  defp accepts(%{dismissed: false, status: status} = s, :claim, _)
       when status in ~w(waiting kept),
       do: {:ok, %{s | status: "publishing"}}

  defp accepts(%{status: "publishing"} = s, :published, _),
    do: {:ok, %{s | status: "published", url: "https://github.com/acme/api/pull/1"}}

  defp accepts(%{status: "publishing"} = s, :publish_failed, [uncommitted]),
    do: {:ok, %{s | status: "waiting", uncommitted: s.uncommitted or uncommitted}}

  defp accepts(%{status: "publishing"} = s, :revive, _), do: {:ok, %{s | status: "waiting"}}
  defp accepts(s, :revive, _), do: {:ok, s}
  defp accepts(_s, _name, _args), do: :refused

  defp reported(s, applied, publishing) do
    status =
      cond do
        s.mode == "report" or applied == 0 -> "done"
        publishing == "local" -> "kept"
        publishing == "automatic" -> "publishing"
        true -> "waiting"
      end

    %{s | status: status}
  end

  # --- the pull request and what came after its report ------------------------------------

  @branch "maintenance/2026-12-23"
  @body "The report.\n\n```\nan open fence"

  # Subjects that would be markup, a mention or a reference if they were read as any.
  @subjects ["chore: more", "fixes #12 @octocat", "a ``` b", "`", "<!-- x", "- x](y"]

  # A report git did not answer for keeps no commit, as a run from before they were kept.
  defp branch_step do
    frequency([
      {5, {:commit, elements(@subjects)}},
      {1, :merge_base},
      {3, {:amend, elements(@subjects)}},
      {2, :reset},
      {2, :report},
      {1, :report_unknown}
    ])
  end

  # Each case is a repository and a few git processes a step, so there are fewer.
  property "a pull request says what its branch got after the last report",
    numtests: HalC2.Prop.numtests(30) do
    forall steps <- resize(12, list(branch_step())) do
      dir =
        Path.expand(
          "../../tmp/prop/maintenance-#{System.pid()}-#{System.unique_integer([:positive])}",
          __DIR__
        )

      File.mkdir_p!(dir)

      try do
        git!(dir, ~w(init -q -b main))
        git!(dir, ~w(commit -q --allow-empty -m start))
        git!(dir, ["checkout", "-q", "-b", @branch])
        git!(dir, ~w(commit -q --allow-empty -m applied))

        # The branch's own commits, latest first, the one the last report was made at, and
        # the run its first report was kept on.
        state = {[git!(dir, ~w(rev-parse HEAD))], nil, start("fix")}

        {commits, reported, run} =
          Enum.reduce([:report | steps], state, &branch_step(&1, dir, &2))

        {:ok, tip} = AfterReport.tip(dir, @branch)
        since = AfterReport.since(dir, run["reportCommit"], tip, "main")
        described = Report.described(run["body"], since)

        (tip == hd(commits) and says?(described, commits, reported))
        |> when_fail(IO.puts("Steps: #{inspect(steps)}\nDescription:\n#{described}"))
        |> aggregate(if(is_tuple(since), do: [:commits], else: [since]))
      after
        File.rm_rf!(dir)
      end
    end
  end

  defp branch_step({:commit, subject}, dir, {commits, reported, run}) do
    git!(dir, ["commit", "-q", "--allow-empty", "-m", subject])
    {[git!(dir, ~w(rev-parse HEAD)) | commits], reported, run}
  end

  # The base got a commit that is not the branch's own; the merge of it is.
  defp branch_step(:merge_base, dir, {commits, reported, run}) do
    theirs = git!(dir, ["commit-tree", "main^{tree}", "-p", "main", "-m", "theirs"])
    git!(dir, ["update-ref", "refs/heads/main", theirs])
    git!(dir, ~w(merge -q --no-ff -m merged main))
    {[git!(dir, ~w(rev-parse HEAD)) | commits], reported, run}
  end

  defp branch_step({:amend, subject}, dir, {[_ | commits], reported, run}) do
    git!(dir, ["commit", "-q", "--amend", "--allow-empty", "-m", subject])
    {[git!(dir, ~w(rev-parse HEAD)) | commits], reported, run}
  end

  defp branch_step(:reset, _dir, {[_only], _reported, _run} = state), do: state

  defp branch_step(:reset, dir, {[_ | commits], reported, run}) do
    git!(dir, ~w(reset -q --hard HEAD~1))
    {commits, reported, run}
  end

  defp branch_step(:report, dir, {commits, _reported, run}),
    do: {commits, hd(commits), report_at(run, AfterReport.reported_at(dir, @branch))}

  defp branch_step(:report_unknown, dir, {commits, _reported, run}),
    do: {commits, nil, report_at(run, AfterReport.reported_at(dir, "maintenance/gone"))}

  # A run takes another report once its pull request was refused over uncommitted work.
  defp report_at(run, commit) do
    {:ok, run} = Runs.reported(run, %{"summary" => "s"}, 1, @body, "automatic", commit)
    {:ok, run} = Runs.publish_failed(run, "refused", true)
    run
  end

  defp says?(described, commits, reported) do
    note = String.replace_suffix(described, @body, "")
    after_it = Enum.take_while(commits, &(&1 != reported))

    String.ends_with?(described, @body) and
      cond do
        reported == nil ->
          note =~ ~r/\AHAL-C2 could not tell [^\n]+\n\n\z/

        after_it == [] ->
          note == ""

        reported not in commits ->
          note =~ ~r/\AThis branch was rewritten [^\n]+\n\n\z/

        true ->
          [_intro, list, ""] = String.split(note, "\n\n")
          names?(String.split(list, "\n"), Enum.reverse(after_it))
      end
  end

  # The first five, each by its short id with its subject in code, then how many more.
  defp names?(lines, commits) do
    {named, more} = Enum.split(lines, min(5, length(commits)))

    Enum.all?(Enum.zip(named, commits), fn {line, commit} ->
      [_, id, fence, inside] = Regex.run(~r/\A- ([0-9a-f]{4,40}) (`+)(.*[^`])\2\z/, line)
      runs = List.flatten(Regex.scan(~r/`+/, inside))
      String.starts_with?(commit, id) and fence not in runs
    end) and
      more == if(length(commits) > 5, do: ["- and #{length(commits) - 5} more"], else: [])
  end

  defp git!(dir, args) do
    identity = ~w(-c user.name=Test -c user.email=test@example.com)
    env = [{"GIT_CONFIG_GLOBAL", "/dev/null"}, {"GIT_CONFIG_NOSYSTEM", "1"}]
    {out, 0} = System.cmd("git", identity ++ args, cd: dir, env: env, stderr_to_stdout: true)
    String.trim(out)
  end

  # --- the schedule ----------------------------------------------------------------------

  defp moment do
    let {days, seconds} <- {integer(0, 3_000), integer(0, 86_399)} do
      ~N[2024-01-01 00:00:00] |> NaiveDateTime.add(days * 86_400 + seconds)
    end
  end

  defp schedule do
    let {kind, weekday, hours, minutes} <-
          {elements(~w(daily weekly)), elements(Schedule.weekdays()), integer(0, 23),
           integer(0, 59)} do
      time =
        String.pad_leading("#{hours}", 2, "0") <> ":" <> String.pad_leading("#{minutes}", 2, "0")

      %{"schedule" => kind, "weekday" => weekday, "time" => time}
    end
  end

  property "the last slot is at or before now, and the next one period after it",
    numtests: HalC2.Prop.numtests(200) do
    forall {settings, now} <- {schedule(), moment()} do
      last = Schedule.last_slot(settings, now)
      next = Schedule.next_slot(settings, now)
      days = if settings["schedule"] == "daily", do: 1, else: 7
      {:ok, time} = Time.from_iso8601(settings["time"] <> ":00")

      NaiveDateTime.compare(last, now) != :gt and NaiveDateTime.compare(next, now) == :gt and
        NaiveDateTime.diff(next, last) == days * 86_400 and
        NaiveDateTime.to_time(last) == time and
        (days == 1 or
           Date.day_of_week(last) ==
             Enum.find_index(Schedule.weekdays(), &(&1 == settings["weekday"])) + 1)
    end
  end

  property "a run is due only for a slot later than the one handled",
    numtests: HalC2.Prop.numtests(200) do
    forall {settings, handled, now} <- {schedule(), moment(), moment()} do
      last = Schedule.last_slot(settings, now)
      due = Schedule.due?(settings, NaiveDateTime.to_iso8601(handled), now)

      due == (NaiveDateTime.compare(last, handled) == :gt) and
        not Schedule.due?(settings, nil, now) and
        not Schedule.due?(%{settings | "schedule" => "manual"}, nil, now) and
        not Schedule.due?(settings, NaiveDateTime.to_iso8601(last), now)
    end
  end

  property "daily and weekly settings round-trip with trigger.schedule node config",
    numtests: HalC2.Prop.numtests(200) do
    forall settings <- schedule() do
      {:ok, config} = Schedule.to_node_config(settings)
      {:ok, back} = Schedule.from_node_config(config)

      expected =
        if settings["schedule"] == "daily",
          do: Map.take(settings, ~w(schedule time)),
          else: Map.take(settings, ~w(schedule weekday time))

      string_config =
        Map.update!(config, "weekdays", fn days -> Enum.map(days, &" #{&1} ") end)

      back == expected and
        Schedule.from_node_config(string_config) == {:ok, expected} and
        Schedule.to_node_config(%{settings | "schedule" => "manual"}) == :manual and
        Schedule.from_node_config(%{"everyMinutes" => 60}) == :custom and
        Schedule.from_node_config(%{"timeOfDay" => "06:00", "weekdays" => [1, 3]}) == :custom and
        Schedule.from_node_config(%{"timeOfDay" => "06:00", "weekdays" => ["1", "3"]}) == :custom and
        Schedule.from_node_config(%{"runAt" => "2026-05-01T06:00:00Z"}) == :custom
    end
  end

  property "normalize_weekdays parses integer and trimmed string weekdays identically",
    numtests: HalC2.Prop.numtests(200) do
    forall {days, pad_left, pad_right} <-
             {list(integer(0, 6)), elements(["", " ", "  "]), elements(["", " ", "\t"])} do
      as_strings = Enum.map(days, &"#{pad_left}#{&1}#{pad_right}")
      mixed = Enum.zip_with(days, as_strings, fn i, s -> if rem(i, 2) == 0, do: i, else: s end)
      expected = {:ok, days |> Enum.uniq() |> Enum.sort()}

      Schedule.normalize_weekdays(days) == expected and
        Schedule.normalize_weekdays(as_strings) == expected and
        Schedule.normalize_weekdays(mixed) == expected and
        Schedule.normalize_weekdays(["7"]) == :error and
        Schedule.normalize_weekdays(["-1"]) == :error and
        Schedule.normalize_weekdays(["fri"]) == :error
    end
  end

  defp non_local_or_bad_stamp do
    oneof([
      let(m <- moment(), do: NaiveDateTime.to_iso8601(m) <> "Z"),
      let(m <- moment(), do: NaiveDateTime.to_iso8601(m) <> ".000Z"),
      let(m <- moment(), do: NaiveDateTime.to_iso8601(m) <> "+02:00"),
      let(m <- moment(), do: NaiveDateTime.to_iso8601(m) <> "-05:00"),
      elements(["", "not-a-timestamp", "2026-02-30T06:00:00", "2026-01-06T06:00:00\n", 123, nil])
    ])
  end

  property "non-local and malformed slot stamps are never due and heal safely on plan",
    numtests: HalC2.Prop.numtests(200) do
    forall {settings, now, bad_stamp} <- {schedule(), moment(), non_local_or_bad_stamp()} do
      stamp = NaiveDateTime.to_iso8601(Schedule.last_slot(settings, now))

      {starting, planned} =
        Schedule.plan(settings, ["acme/a"], %{"acme/a" => bad_stamp}, now, fn _ -> false end, 1)

      not Schedule.local_slot?(bad_stamp) and
        not Schedule.due?(settings, bad_stamp, now) and
        starting == [] and
        planned == %{"acme/a" => stamp}
    end
  end

  @repositories ~w(acme/a acme/b acme/c acme/d)

  # Repositories with the slot each last handled (or none yet), the ones held by a
  # run, and the room left for runs at once (below zero when the limit was lowered).
  defp plan_input do
    let {settings, now, handled, held, room} <-
          {schedule(), moment(), vector(length(@repositories), oneof([nil, moment()])),
           list(elements(@repositories)), integer(-2, 5)} do
      slots =
        for {repository, moment} <- Enum.zip(@repositories, handled),
            moment != nil,
            into: %{},
            do: {repository, NaiveDateTime.to_iso8601(moment)}

      {settings, now, slots, MapSet.new(held), room}
    end
  end

  property "a plan starts what is due and unheld, as far as there is room, and keeps the rest due",
    numtests: HalC2.Prop.numtests(200) do
    forall {settings, now, slots, held, room} <- plan_input() do
      held? = &MapSet.member?(held, &1)
      {starting, planned} = Schedule.plan(settings, @repositories, slots, now, held?, room)
      stamp = NaiveDateTime.to_iso8601(Schedule.last_slot(settings, now))

      startable =
        Enum.filter(
          @repositories,
          &(Map.has_key?(slots, &1) and Schedule.due?(settings, slots[&1], now) and not held?.(&1))
        )

      waiting = startable -- starting

      # Another plan, as after a refused start gave its slot back, starts the ones
      # kept waiting once there is room.
      {later, _} = Schedule.plan(settings, @repositories, planned, now, held?, length(waiting))

      starting == Enum.take(startable, max(room, 0)) and
        Enum.all?(waiting, &Schedule.due?(settings, planned[&1], now)) and
        Enum.all?(@repositories -- waiting, &(planned[&1] == stamp or planned[&1] == slots[&1])) and
        Enum.all?(starting, &(planned[&1] == stamp)) and
        Map.keys(planned) |> Enum.sort() == @repositories and
        later == waiting
    end
  end

  property "a custom flow trigger starts each unhandled, unheld repository once per stamp",
    numtests: HalC2.Prop.numtests(200) do
    forall {_settings, now, slots, held, room} <- plan_input() do
      held? = &MapSet.member?(held, &1)
      stamp = NaiveDateTime.to_iso8601(now)
      {starting, planned} = Schedule.plan_custom(@repositories, slots, stamp, held?, room)

      startable =
        Enum.filter(@repositories, &(slots[&1] != stamp and not held?.(&1)))

      waiting = startable -- starting

      # Repeating the same stamp starts only what was kept waiting for room, never duplicates.
      {later, after_later} =
        Schedule.plan_custom(@repositories, planned, stamp, held?, length(waiting))

      {again, _} =
        Schedule.plan_custom(@repositories, after_later, stamp, held?, length(@repositories))

      starting == Enum.take(startable, max(room, 0)) and
        Enum.all?(starting, &(planned[&1] == stamp)) and
        later == waiting and
        again == []
    end
  end

  # A start refused for the runs at once gives back the slot it was planned from. When
  # the schedule changed meanwhile that slot is nil, and the repository must come back
  # as new, stamped and due on the next slot, never stuck on a nil slot.
  property "a slot given back as nil leaves the repository due on the next slot",
    numtests: HalC2.Prop.numtests(200) do
    forall {settings, now, slots, _held, _room} <- plan_input() do
      Enum.all?(@repositories, fn repository ->
        given = Schedule.give_back(slots, repository, nil)
        {_, replanned} = Schedule.plan(settings, @repositories, given, now, fn _ -> false end, 0)

        case Schedule.next_slot(settings, now) do
          nil ->
            true

          later ->
            Schedule.due?(settings, replanned[repository], NaiveDateTime.add(later, 1))
        end
      end)
    end
  end

  property "next_node_run computes future instants for custom flow schedules",
    numtests: HalC2.Prop.numtests(200) do
    forall {now_local, minutes, weekdays, hours, mins, delta_secs} <-
             {moment(), integer(1, 1_440), non_empty(list(integer(0, 6))), integer(0, 23),
              integer(0, 59), integer(1, 86_400)} do
      now_utc = DateTime.from_naive!(now_local, "Etc/UTC")

      time =
        String.pad_leading("#{hours}", 2, "0") <> ":" <> String.pad_leading("#{mins}", 2, "0")

      {:ok, expected_time} = Time.from_iso8601(time <> ":00")
      uniq_days = weekdays |> Enum.uniq() |> Enum.sort()

      {:utc, interval_next} =
        Schedule.next_node_run(%{"everyMinutes" => minutes}, now_local, now_utc)

      {:local, fixed_next} =
        Schedule.next_node_run(
          %{"timeOfDay" => time, "weekdays" => uniq_days},
          now_local,
          now_utc
        )

      future_at = DateTime.add(now_utc, delta_secs, :second)
      past_at = DateTime.add(now_utc, -delta_secs, :second)

      DateTime.diff(interval_next, now_utc, :millisecond) == minutes * 60_000 and
        NaiveDateTime.compare(fixed_next, now_local) == :gt and
        NaiveDateTime.diff(fixed_next, now_local) <= 7 * 86_400 and
        NaiveDateTime.to_time(fixed_next) == expected_time and
        rem(Date.day_of_week(fixed_next), 7) in uniq_days and
        Schedule.next_node_run(
          %{"runAt" => DateTime.to_iso8601(future_at)},
          now_local,
          now_utc
        ) == {:utc, future_at} and
        Schedule.next_node_run(
          %{"runAt" => DateTime.to_iso8601(past_at)},
          now_local,
          now_utc
        ) == nil and
        Schedule.next_node_run(%{"webhook" => %{"secret" => "x"}}, now_local, now_utc) == nil and
        Schedule.next_node_run(%{"webhook" => true}, now_local, now_utc) == nil and
        Schedule.from_node_config(%{"webhook" => %{"secret" => "x"}}) == :custom and
        Schedule.from_node_config(%{"webhook" => true}) == :custom
    end
  end

  # --- redaction -------------------------------------------------------------------------

  defp token_char, do: elements(Enum.concat([?a..?z, ?A..?Z, ?0..?9]) |> Enum.map(&<<&1>>))

  defp secret do
    let {kind, chars} <- {integer(0, 4), vector(36, token_char())} do
      tail = Enum.join(chars)

      case kind do
        0 -> "ghp_" <> tail
        1 -> "github_pat_" <> tail
        2 -> "sk-" <> tail
        3 -> "AKIA" <> String.upcase(String.slice(tail, 0, 16))
        4 -> "-----BEGIN PRIVATE KEY-----\n#{tail}\n-----END PRIVATE KEY-----"
      end
    end
  end

  @prose ["The log said", "and then", "failed:", "\n", "", "ok"]
  defp prose, do: elements(@prose)

  # Parts are joined with a space: a token in a log stands apart from its neighbours,
  # and one run into a word is not told from the word.
  property "a redacted text keeps no secret, and redacting again changes nothing",
    numtests: HalC2.Prop.numtests(200) do
    forall parts <- list(oneof([prose(), secret()])) do
      text = Enum.join(parts, " ")
      redacted = Report.redact(text)
      secrets = Enum.reject(parts, &(&1 in @prose))

      Report.redact(redacted) == redacted and
        Enum.all?(secrets, &(not String.contains?(redacted, &1))) and
        (secrets == [] or String.contains?(redacted, "[redacted"))
    end
  end
end

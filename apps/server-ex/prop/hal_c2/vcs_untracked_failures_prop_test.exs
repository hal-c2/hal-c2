defmodule HalC2.VcsUntrackedFailuresPropTest do
  @moduledoc """
  A state machine over one checkout's status reads (`HalC2.Vcs.read_status/1`) and the
  memory of untracked listings that failed (`HalC2.Vcs.UntrackedFailures`, upstream
  #34460). Untracked folders come and go, one of them too big to list one by one within
  the status output limit; time passes; the memory's server restarts, or is upgraded in
  place from before it remembered other MCs' markers. Another MC's home
  comes and goes too, at the checkout's top or as all there is in an untracked folder.
  After each read:

  - the untracked files were listed one by one exactly when no failure was remembered,
    its retry time had come, or the untracked roots had changed since it failed;
  - a listing that failed is retried a minute later, then after twice as long each time
    it fails again, up to 30 minutes; one that worked forgets the failure, and so does a
    restart or that upgrade;
  - the read still answers, with the tracked change counted and the too-big folder shown
    as one entry;
  - the other MC's home is in no status, and its marker is looked for, which takes a walk
    of all untracked files too, only with a listing that failed;
  - the memory then holds the roots of the failure the read remembered, or nothing once a
    listing worked, and it holds them until the retry time, not past it. The
    markers found with the failure it holds past that too, for a retry that finds none.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.Vcs.UntrackedFailures

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  @minute 60_000
  @max_delay 30 * @minute

  property "a failed untracked listing is retried on its backoff, or when the roots change",
    numtests: HalC2.Prop.numtests(200),
    max_size: 20 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            home = HalC2.Prop.scratch_home("vcs-untracked")
            work = Path.join(home, "work")
            File.mkdir_p!(work)
            git(work, ~w(init -q -b main))
            File.write!(Path.join(work, "cart.ts"), "one\n")
            git(work, ~w(add cart.ts))
            git(work, ~w(-c user.email=p@example.com -c user.name=P commit -q -m one))
            File.write!(Path.join(work, "cart.ts"), "one\ntwo\n")

            log = Path.join(home, "git-calls")
            script = Path.join(home, "git")
            File.write!(script, "#!/bin/sh\necho \"$*\" >> '#{log}'\nexec git \"$@\"\n")
            File.chmod!(script, 0o755)
            File.touch!(log)

            clock = :atomics.new(1, signed: true)
            HalC2.Prop.put_env(:git_command, script)
            HalC2.Prop.put_env(:vcs_clock, fn -> :atomics.get(clock, 1) end)
            # Listed one by one the big folder prints past this; collapsed it fits.
            HalC2.Prop.put_env(:vcs_status_limits, max_bytes: 4_000)
            HalC2.Prop.start_services([UntrackedFailures])

            Process.put(:case, %{work: work, log: log, clock: clock})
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

  # big: whether the folder too big to list is there; roots: the small untracked files
  # there; homes: where the other MC's homes are; memory: nil, or the failure remembered
  # as %{roots, homes, retry_at, delay}.
  def initial_state, do: %{now: 0, big: false, roots: [], homes: [], memory: nil}

  def command(state) do
    frequency(
      [
        {4, {:call, __MODULE__, :read, []}},
        {2, {:call, __MODULE__, :held, []}},
        {2, {:call, __MODULE__, :pass, [oneof([1_000, @minute, 10 * @minute])]}},
        {2, {:call, __MODULE__, :set_big, [not state.big]}},
        {1, {:call, __MODULE__, :toggle_root, [oneof(~w(a.txt b.txt))]}},
        {1, {:call, __MODULE__, :toggle_home, [oneof(~w(mc-home tools/mc-home))]}},
        {1, {:call, __MODULE__, :restart, []}},
        {1, {:call, __MODULE__, :upgrade, []}}
      ] ++ edges(state)
    )
  end

  # Steps to just before and exactly at a remembered failure's retry time, where a
  # wrong delay shows; likely whenever a failure is remembered.
  defp edges(%{memory: %{retry_at: at}, now: now}) when at - now > 1,
    do: [{3, {:call, __MODULE__, :pass, [oneof([at - now - 1, at - now])]}}]

  defp edges(_state), do: []

  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, :pass, [ms]}), do: %{state | now: state.now + ms}
  def next_state(state, _result, {:call, _, :set_big, [big]}), do: %{state | big: big}

  def next_state(state, _result, {:call, _, :toggle_root, [root]}) do
    roots = if root in state.roots, do: state.roots -- [root], else: [root | state.roots]
    %{state | roots: roots}
  end

  def next_state(state, _result, {:call, _, :toggle_home, [home]}) do
    homes = if home in state.homes, do: state.homes -- [home], else: [home | state.homes]
    %{state | homes: homes}
  end

  def next_state(state, _result, {:call, _, op, []}) when op in [:restart, :upgrade],
    do: %{state | memory: nil}

  def next_state(state, _result, {:call, _, :held, []}), do: state

  def next_state(state, _result, {:call, _, :read, []}) do
    cond do
      not lists?(state) ->
        state

      state.big ->
        delay = if state.memory, do: min(state.memory.delay * 2, @max_delay), else: @minute

        %{
          state
          | memory: %{
              roots: roots_now(state),
              homes: homes_found(state),
              retry_at: state.now + delay,
              delay: delay
            }
        }

      true ->
        %{state | memory: nil}
    end
  end

  def postcondition(state, {:call, _, :read, []}, {listed, looked, status, held}) do
    files = Map.new(status["workingTree"]["files"], &{&1["path"], &1})
    memory = next_state(state, nil, {:call, __MODULE__, :read, []}).memory

    listed == if(lists?(state), do: 1, else: 0) and
      looked == if(lists?(state) and state.big, do: 1, else: 0) and
      not Enum.any?(Map.keys(files), &String.starts_with?(&1, ["mc-home", "tools"])) and
      held == (memory && memory.roots) and
      match?(%{"insertions" => 1, "deletions" => 0}, files["cart.ts"]) and
      Map.has_key?(files, "vendor/") == state.big and
      Enum.all?(state.roots, &Map.has_key?(files, &1))
  end

  def postcondition(state, {:call, _, :held, []}, {held, markers}) do
    homes = if state.memory, do: state.memory.homes, else: []

    Enum.sort(markers) == Enum.sort(for home <- homes, do: "#{home}/.hal-c2-mc") and
      held ==
        case state.memory do
          %{retry_at: at, roots: roots} when state.now < at -> roots
          _ -> nil
        end
  end

  def postcondition(_state, _call, _result), do: true

  defp lists?(%{memory: nil}), do: true

  # A home that came since inside a folder shows as that folder, a root that is new; one
  # that is a root itself is known without a listing.
  defp lists?(state),
    do:
      state.now >= state.memory.retry_at or state.memory.roots != roots_now(state) or
        ("tools/mc-home" in state.homes and "tools/mc-home" not in state.memory.homes)

  # A look that finds none may have failed, so what the failure before found is kept.
  defp homes_found(%{homes: [], memory: %{homes: homes}}), do: homes
  defp homes_found(state), do: state.homes

  defp roots_now(state),
    do: Enum.sort(if(state.big, do: ["vendor/" | state.roots], else: state.roots))

  # --- commands ------------------------------------------------------------------------

  # How many listings one by one the read made and how many looks for markers, the status
  # it answered, and the untracked roots the memory holds for the checkout after it.
  def read do
    %{work: work, log: log} = Process.get(:case)
    before = calls(log)
    {:ok, status} = HalC2.Vcs.read_status(work)
    made = Enum.drop(calls(log), length(before))
    listed = Enum.count(made, &String.contains?(&1, "--untracked-files=all"))
    looked = Enum.count(made, &String.contains?(&1, "ls-files --others"))
    {held, _markers} = held()
    {listed, looked, status, held}
  end

  # The untracked roots the memory holds for the checkout now, and the markers, as a status
  # read asks.
  def held do
    %{work: work, clock: clock} = Process.get(:case)
    held = with {roots, _} <- UntrackedFailures.held(work, :atomics.get(clock, 1)), do: roots
    {held, UntrackedFailures.markers(work)}
  end

  def pass(ms), do: :atomics.add(Process.get(:case).clock, 1, ms)

  def set_big(true) do
    vendor = Path.join(Process.get(:case).work, "vendor")
    File.mkdir_p!(vendor)

    for n <- 1..300,
        do: File.write!(Path.join(vendor, "package-#{n}-with-a-long-name.js"), "x\n")
  end

  def set_big(false), do: File.rm_rf!(Path.join(Process.get(:case).work, "vendor"))

  def toggle_root(root) do
    path = Path.join(Process.get(:case).work, root)
    if File.exists?(path), do: File.rm!(path), else: File.write!(path, "x\n")
  end

  def toggle_home(home) do
    path = Path.join(Process.get(:case).work, home)

    if File.exists?(path) do
      File.rm_rf!(path)
      # Only an empty folder goes with it.
      File.rmdir(Path.dirname(path))
    else
      File.mkdir_p!(path)
      File.write!(Path.join(path, "access-token"), "secret\n")
      :ok = HalC2.HomeMarker.write(path)
    end
  end

  def restart, do: HalC2.Prop.restart_service(UntrackedFailures)

  # An upgrade in place, with the table as the version before markers had it.
  def upgrade do
    :ok = :sys.suspend(UntrackedFailures)

    # Only the table's owner may write to it.
    :sys.replace_state(UntrackedFailures, fn state ->
      for {cwd, {roots, _markers}, at, delay} <- :ets.tab2list(UntrackedFailures),
          do: :ets.insert(UntrackedFailures, {cwd, roots, at, delay})

      state
    end)

    :ok = :sys.change_code(UntrackedFailures, UntrackedFailures, nil, [])
    :sys.resume(UntrackedFailures)
  end

  defp calls(log), do: log |> File.read!() |> String.split("\n", trim: true)

  defp git(cwd, args), do: {_, 0} = System.cmd("git", args, cd: cwd, stderr_to_stdout: true)
end

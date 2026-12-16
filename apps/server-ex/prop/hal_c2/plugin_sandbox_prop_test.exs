defmodule HalC2.PluginSandboxPropTest do
  @moduledoc """
  The host of a plugin's sandbox (`HalC2.Plugins.Sandbox`) as a state machine over
  calls, crashes, hangs, boots that fail and restarts of the plugin, with a shell script
  for the sandbox: it says it is ready (unless the test broke it, when it stops as it
  starts) and answers each request by the function's name: `ok` with `{:ok, 1}`, `fail`
  with a failure, `crash` by exiting, `hang` never.

  After every step:

  - a call answers what the function did, and a crash or a hang fails that call alone;
  - a sandbox that never got ready fails the call and is not counted as a crash, and
    one that did keeps running however its script changes since;
  - past `max_restarts` crashes (the window is wider than any case) every call says
    the sandbox stays off, whatever it would have done;
  - a restart of the plugin forgets the crashes and starts it again;
  - where bubblewrap is refused user namespaces (a fake `bwrap` that fails as AppArmor
    makes it), a sandbox that has to start fails the call saying so, without counting
    a crash; it asks again on every start until it is let, and once let it is not
    asked again. `Sandbox.check/0`, which the plugin list reads, answers the last
    probe and probes only when there was none, across restarts of the plugin;
  - `Sandbox.wake/1`, which listing the plugins sends a sandbox whose boot failed, boots
    one with no VM whose last start was refused as its next call would (asking the probe
    again), at most once a minute on the MC's monotonic clock, and leaves any other
    alone: a running or given-up one, one that crashed, and one whose script stopped as
    it started, which so boots at most once however often the plugins are listed.
  """
  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.Plugins.Sandbox

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  @max_restarts 2
  @namespaces ~w(--unshare-all --unshare-user --disable-userns)
  @refusal "bwrap: setting up uid map: Permission denied"
  # A call's own timeout and the grace past it: a hang is a crash after both.
  @timeout 50
  @grace 50

  @script ~S"""
  [ -e "$1" ] && exit 5
  echo '{"ready":true,"modules":["M"],"specs":{}}'
  while IFS= read -r line; do
    id=${line#\{\"id\":}
    id=${id%%,*}
    case "$line" in
      *'"function":"ok"'*) echo "{\"id\":$id,\"tag\":\"ok\",\"value\":1}" ;;
      *'"function":"fail"'*) echo "{\"id\":$id,\"failed\":\"no\"}" ;;
      *'"function":"crash"'*) exit 3 ;;
    esac
  done
  """

  property "a sandbox fails a call alone, boots again after a crash and gives up past its limits",
    numtests: HalC2.Prop.numtests(100) do
    trap_exit do
      forall cmds <- commands(__MODULE__) do
        HalC2.Prop.explain(
          fn ->
            {history, state, result} =
              try do
                begin_case()
                run_commands(__MODULE__, cmds)
              after
                end_case()
              end

            (result == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  # -- The model -----------------------------------------------------------------
  #
  # `vm`: a sandbox is running; `broken`: its script stops as it starts; `crashes`: how
  # often it crashed since the plugin started; `off`: it gave up; `refused`: bubblewrap
  # is refused user namespaces now; `probed`: what the MC kept of its last probe (nil
  # before one), which outlives the plugin; `turned_away`: the sandbox's last start was
  # refused, which is when `wake/0` boots it; `fresh`: no wake has booted it in the last
  # minute (`tick/0` moves the clock a minute on).

  def initial_state,
    do: %{
      vm: false,
      broken: false,
      crashes: 0,
      off: false,
      refused: false,
      probed: nil,
      turned_away: false,
      fresh: true
    }

  def command(_s) do
    frequency([
      {6, {:call, __MODULE__, :call, [oneof([:ok, :fail, :crash, :hang])]}},
      {1, {:call, __MODULE__, :break, [boolean()]}},
      {2, {:call, __MODULE__, :refuse, [boolean()]}},
      {1, {:call, __MODULE__, :check, []}},
      {2, {:call, __MODULE__, :wake, []}},
      {1, {:call, __MODULE__, :tick, []}},
      {1, {:call, __MODULE__, :restart, []}}
    ])
  end

  def precondition(_s, _call), do: true

  def next_state(s, _result, {:call, _, :call, [_]}) when s.off, do: s

  # A sandbox that has to start probes first, unless the last probe let it.
  def next_state(s, _result, {:call, _, :call, [function]}) when not s.vm do
    if starts?(s),
      do: called(%{s | probed: :ok, turned_away: false}, function),
      else: %{s | probed: :refused, turned_away: true}
  end

  def next_state(s, _result, {:call, _, :call, [function]}), do: called(s, function)

  def next_state(s, _result, {:call, _, :wake, []}) do
    case woken(s) do
      :left -> s
      :refused -> %{s | probed: :refused, fresh: false}
      :failed -> %{s | probed: :ok, turned_away: false, fresh: false}
      :booted -> %{s | probed: :ok, turned_away: false, vm: true, fresh: false}
    end
  end

  def next_state(s, _result, {:call, _, :break, [broken]}), do: %{s | broken: broken}
  def next_state(s, _result, {:call, _, :refuse, [refused]}), do: %{s | refused: refused}
  def next_state(s, _result, {:call, _, :check, []}), do: %{s | probed: kept(s)}

  def next_state(s, _result, {:call, _, :restart, []}),
    do: %{s | vm: false, crashes: 0, off: false, turned_away: false, fresh: true}

  def next_state(s, _result, {:call, _, :tick, []}), do: %{s | fresh: true}

  defp called(s, _function) when not s.vm and s.broken, do: s

  defp called(s, function) when function in [:crash, :hang] do
    crashes = s.crashes + 1
    %{s | vm: false, crashes: crashes, off: crashes > @max_restarts}
  end

  defp called(s, _function), do: %{s | vm: true}

  defp starts?(s), do: s.probed == :ok or not s.refused

  # What a wake does: only a sandbox with no VM whose last start was refused starts, and
  # no more than once a minute.
  defp woken(s) when s.off or s.vm or not s.turned_away or not s.fresh, do: :left

  defp woken(s),
    do: if(not starts?(s), do: :refused, else: if(s.broken, do: :failed, else: :booted))

  defp kept(%{probed: nil} = s), do: if(s.refused, do: :refused, else: :ok)
  defp kept(s), do: s.probed

  def postcondition(s, {:call, _, :wake, []}, result), do: result == woken(s)

  def postcondition(s, {:call, _, :check, []}, result) do
    case kept(s) do
      :ok -> result == :ok
      :refused -> refusal?(result)
    end
  end

  def postcondition(s, {:call, _, :call, [function]}, result) do
    cond do
      s.off ->
        match?({:error, "plugin's sandbox stopped " <> _}, result) and off?(result)

      not s.vm and not starts?(s) ->
        match?({:error, "plugin's sandbox cannot start: " <> _}, result) and refusal?(result)

      not s.vm and s.broken ->
        match?({:error, "plugin's sandbox stopped as it started" <> _}, result)

      function == :ok ->
        result == {:ok, 1}

      function == :fail ->
        result == {:error, "no"}

      function == :crash ->
        result == {:error, "plugin's sandbox stopped (status 3)."}

      function == :hang ->
        result == {:error, "plugin's sandbox did not answer in time."}
    end
  end

  def postcondition(_s, _call, result), do: result == :ok

  defp refusal?({:error, message}),
    do: message =~ "needs unprivileged user namespaces" and message =~ @refusal

  defp refusal?(_result), do: false

  defp off?({:error, message}), do: message =~ "stays off until the plugin starts again"

  # -- Commands ------------------------------------------------------------------

  def call(function),
    do: Sandbox.call(Process.get(:sandbox), "M", to_string(function), [], @timeout)

  def break(true), do: File.write!(Process.get(:broken), "")
  def break(false), do: File.rm_rf!(Process.get(:broken)) && :ok

  def refuse(true), do: File.write!(Process.get(:refused), "")
  def refuse(false), do: File.rm_rf!(Process.get(:refused)) && :ok

  # What the plugin list reads.
  def check, do: Sandbox.check()

  # What listing the plugins does (`Sandbox.wake/1`), and what came of it: `:booted`
  # (its specs, once ready), `:failed` (its script stopped as it started), `:refused` (it
  # tried and could not start, which a repeated reason does not tell again) or `:left`.
  def wake do
    pid = Process.get(:sandbox)
    flush_receipts()
    before = :sys.get_state(pid).woken_at
    :ok = Sandbox.wake(pid)

    case :sys.get_state(pid) do
      %{status: :booting} ->
        receive do
          {:sandbox_specs, "plugin", _specs} -> :booted
          {:sandbox_down, "plugin", _why} -> :failed
        after
          5_000 -> :never_ready
        end

      %{woken_at: ^before} ->
        :left

      _tried ->
        :refused
    end
  end

  # A minute passes on the sandbox's clock.
  def tick, do: :atomics.add(Process.get(:clock), 1, 60_000)

  defp flush_receipts do
    receive do
      {:sandbox_specs, _, _} -> flush_receipts()
      {:sandbox_down, _, _} -> flush_receipts()
    after
      0 -> :ok
    end
  end

  # The plugin starts again: a new host, as its supervisor would start.
  def restart do
    :ok = GenServer.stop(Process.get(:sandbox))
    start()
  end

  defp start do
    script = Process.get(:script)
    broken = Process.get(:broken)
    bwrap = Process.get(:bwrap)
    clock = Process.get(:clock)
    sh = System.find_executable("sh")

    {:ok, pid} =
      Sandbox.start_link(
        {"plugin", "unused",
         [
           name: nil,
           command: fn -> boot_command(bwrap, sh, script, broken) end,
           grace: @grace,
           boot_timeout: 5_000,
           max_restarts: @max_restarts,
           max_seconds: 3_600,
           notify: self(),
           now: fn -> :atomics.get(clock, 1) end
         ]}
      )

    Process.put(:sandbox, pid)
    :ok
  end

  # As `Sandbox.command/1` does: the probe, asked again after a refusal, then the VM.
  defp boot_command(bwrap, sh, script, broken) do
    with :ok <-
           HalC2.Bwrap.namespaces(bwrap, @namespaces, "Sandboxed plugin code", retry: true),
         do: {:ok, [sh, script, broken]}
  end

  defp begin_case do
    dir = HalC2.Prop.scratch_home("plugin-sandbox")
    script = Path.join(dir, "sandbox.sh")
    File.write!(script, @script)
    # A bwrap of this case's own, so no probe kept from another case answers for it.
    refused = Path.join(dir, "refused")
    bwrap = Path.join(dir, "bwrap")

    File.write!(
      bwrap,
      "#!/bin/sh\n[ -e '#{refused}' ] && { echo '#{@refusal}' >&2; exit 1; }\nexit 0\n"
    )

    File.chmod!(bwrap, 0o755)
    Application.put_env(:hal_c2, :bwrap_paths, %{"bwrap" => bwrap, "prlimit" => bwrap})
    # `HalC2.Bwrap.executable/1` answers Linux only; the fake bwrap runs anywhere.
    Application.put_env(:hal_c2, :os_type, {:unix, :linux})
    Process.put(:refused, refused)
    Process.put(:clock, :atomics.new(1, signed: true))
    Process.put(:bwrap, bwrap)
    Process.put(:script, script)
    Process.put(:broken, Path.join(dir, "broken"))
    start()
  end

  defp end_case do
    Application.delete_env(:hal_c2, :bwrap_paths)
    Application.delete_env(:hal_c2, :os_type)

    with pid when is_pid(pid) <- Process.delete(:sandbox),
         true <- Process.alive?(pid),
         do: GenServer.stop(pid)
  end
end

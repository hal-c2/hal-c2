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
  - a restart of the plugin forgets the crashes and starts it again.
  """
  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.Plugins.Sandbox

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  @max_restarts 2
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
    numtests: HalC2.Prop.numtests(30) do
    trap_exit do
      forall cmds <- commands(__MODULE__) do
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
      end
    end
  end

  # -- The model -----------------------------------------------------------------
  #
  # `vm`: a sandbox is running; `broken`: its script stops as it starts; `crashes`: how
  # often it crashed since the plugin started; `off`: it gave up.

  def initial_state, do: %{vm: false, broken: false, crashes: 0, off: false}

  def command(_s) do
    frequency([
      {6, {:call, __MODULE__, :call, [oneof([:ok, :fail, :crash, :hang])]}},
      {1, {:call, __MODULE__, :break, [boolean()]}},
      {1, {:call, __MODULE__, :restart, []}}
    ])
  end

  def precondition(_s, _call), do: true

  def next_state(s, _result, {:call, _, :call, [_]}) when s.off, do: s
  def next_state(s, _result, {:call, _, :call, [_]}) when not s.vm and s.broken, do: s

  def next_state(s, _result, {:call, _, :call, [function]}) when function in [:crash, :hang] do
    crashes = s.crashes + 1
    %{s | vm: false, crashes: crashes, off: crashes > @max_restarts}
  end

  def next_state(s, _result, {:call, _, :call, [_]}), do: %{s | vm: true}
  def next_state(s, _result, {:call, _, :break, [broken]}), do: %{s | broken: broken}

  def next_state(s, _result, {:call, _, :restart, []}),
    do: %{s | vm: false, crashes: 0, off: false}

  def postcondition(s, {:call, _, :call, [function]}, result) do
    cond do
      s.off ->
        match?({:error, "plugin's sandbox stopped " <> _}, result) and off?(result)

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

  defp off?({:error, message}), do: message =~ "stays off until the plugin starts again"

  # -- Commands ------------------------------------------------------------------

  def call(function),
    do: Sandbox.call(Process.get(:sandbox), "M", to_string(function), [], @timeout)

  def break(true), do: File.write!(Process.get(:broken), "")
  def break(false), do: File.rm_rf!(Process.get(:broken)) && :ok

  # The plugin starts again: a new host, as its supervisor would start.
  def restart do
    :ok = GenServer.stop(Process.get(:sandbox))
    start()
  end

  defp start do
    script = Process.get(:script)
    broken = Process.get(:broken)
    sh = System.find_executable("sh")

    {:ok, pid} =
      Sandbox.start_link(
        {"plugin", "unused",
         [
           name: nil,
           command: fn -> {:ok, [sh, script, broken]} end,
           grace: @grace,
           boot_timeout: 5_000,
           max_restarts: @max_restarts,
           max_seconds: 3_600
         ]}
      )

    Process.put(:sandbox, pid)
    :ok
  end

  defp begin_case do
    dir = HalC2.Prop.scratch_home("plugin-sandbox")
    script = Path.join(dir, "sandbox.sh")
    File.write!(script, @script)
    Process.put(:script, script)
    Process.put(:broken, Path.join(dir, "broken"))
    start()
  end

  defp end_case do
    with pid when is_pid(pid) <- Process.delete(:sandbox),
         true <- Process.alive?(pid),
         do: GenServer.stop(pid)
  end
end

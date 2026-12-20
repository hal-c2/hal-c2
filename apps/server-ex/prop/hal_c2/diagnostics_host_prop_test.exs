defmodule HalC2.DiagnosticsHostPropTest do
  @moduledoc """
  `server.getHostResources` reads the host once for everyone asking together or soon after,
  over any run of clients asking (several at once while the host is being read), readings
  growing old and restarts of `HalC2.Diagnostics`: a client asking while a reading is fresh
  gets that reading without the host being read, everyone asking while it is read gets that
  one reading, and a reading gone stale or a restart means the next ask reads the host again.
  Asking never arms a timer: nothing reads the host when nobody asks.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.Diagnostics

  @moduletag timeout: :infinity

  # Long enough that no reading goes stale while a case runs; `age/0` makes it stale.
  @ttl 3_600_000

  property "the host is read once for everyone asking while a reading is fresh",
    numtests: HalC2.Prop.numtests(30),
    max_size: 20 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            HalC2.Prop.scratch_home("diagnostics_host")
            HalC2.Prop.put_env(:host_reading_ttl_ms, @ttl)
            HalC2.Prop.put_env(:cpu_counters, counters())
            HalC2.Prop.start_services([HalC2.Settings, HalC2.BackgroundPolicy, Diagnostics])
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

  # `fresh` is whether the sampler holds a reading young enough to share.
  def initial_state, do: %{fresh: false}

  def command(state) do
    frequency([
      {5, {:call, __MODULE__, :ask, [integer(1, 3), state.fresh]}},
      {2, {:call, __MODULE__, :age, []}},
      {1, {:call, __MODULE__, :restart, []}}
    ])
  end

  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, :ask, _}), do: %{state | fresh: true}
  def next_state(state, _result, {:call, _, _op, []}), do: %{state | fresh: false}

  # `reads` is how often the host was read for the asks, `readings` what each asker got,
  # `last` the reading the ask before was given.
  def postcondition(state, {:call, _, :ask, [n, _]}, {reads, readings, last, timer}) do
    shared = Enum.uniq(readings)

    length(readings) == n and length(shared) == 1 and timer == nil and
      if(state.fresh, do: reads == 0 and shared == [last], else: reads == 1)
  end

  def postcondition(_state, _call, timer), do: timer == nil

  # The CPU counters, counting each read in `:reads` (a reading reads them twice). The first
  # read of a reading waits for the test's `:go`, so every ask is queued behind it before it
  # is answered.
  defp counters do
    test = self()
    reads = :counters.new(1, [])
    Process.put(:reads, reads)

    fn ->
      n = :counters.get(reads, 1)
      :counters.add(reads, 1, 1)

      if rem(n, 2) == 0 do
        send(test, {:reading, self()})

        # A reading the test never lets go fails its ask, which gives up after 5 seconds.
        receive do
          :go -> :ok
        after
          10_000 -> :ok
        end
      end

      {:ok, {100 + n * 40, 1_000 + n * 100, 8}}
    end
  end

  # `n` clients ask at once. When the model expects a reading, the reader is let go only once
  # every ask has reached the sampler: a call made after the asks is answered after them.
  def ask(n, fresh) do
    reads = Process.get(:reads)
    before = :counters.get(reads, 1)
    requests = for _ <- 1..n, do: :gen_server.send_request(Diagnostics, :host)

    unless fresh do
      receive do
        {:reading, reader} ->
          _ = :sys.get_state(Diagnostics)
          send(reader, :go)
      after
        5_000 -> :no_reading
      end
    end

    readings =
      for request <- requests do
        case :gen_server.receive_response(request, 5_000) do
          {:reply, reading} -> reading
          other -> other
        end
      end

    last = Process.put(:last, hd(readings))
    {div(:counters.get(reads, 1) - before, 2), readings, last, timer()}
  end

  # The reading held was taken longer ago than readings are shared for.
  def age do
    # The cache is the sampler's own table: aged from inside it.
    :sys.replace_state(Diagnostics, fn state ->
      case :ets.lookup(HalC2.Diagnostics.Host, :host) do
        [{:host, at, reading}] ->
          :ets.insert(HalC2.Diagnostics.Host, {:host, at - @ttl - 1, reading})

        [] ->
          :ok
      end

      state
    end)

    timer()
  end

  def restart do
    :ok = HalC2.Prop.restart_service(Diagnostics)
    timer()
  end

  defp timer, do: :sys.get_state(Diagnostics).timer
end

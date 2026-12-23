defmodule HalC2.Prop.CounterExamples do
  @moduledoc """
  PropCheck's counterexample store, one file per counterexample, so `mix prop` runs
  sharing a checkout keep their own.

  PropCheck's own store is one DETS file that each run reads and then empties: two runs
  lose each other's counterexamples, and so does a run of another test file. This server
  takes PropCheck's place (`install/1`) and answers the two calls PropCheck makes of it.
  A file is named after its property and contents and appears by rename, so there is no
  lock for a killed run to leave behind, and a run only ever deletes the file it loaded:
  once that property passes (`HalC2.Prop.CounterExamples.Formatter`) or fails anew.
  """

  use GenServer

  # A temporary file this old belongs to a run that was killed between write and rename.
  @stale_seconds 3600

  @doc "Replaces the running PropCheck store with one keeping its files in `dir`."
  def install(dir) do
    throwaway = Application.fetch_env!(:propcheck, :counter_example_file)
    :ok = Supervisor.terminate_child(Propcheck.Supervisor, PropCheck.CounterStrike)
    File.rm(throwaway)

    {:ok, _} =
      Supervisor.start_child(Propcheck.Supervisor, %{
        id: __MODULE__,
        start: {__MODULE__, :start_link, [dir, [name: PropCheck.CounterStrike]]}
      })

    :ok
  end

  def start_link(dir, opts \\ []), do: GenServer.start_link(__MODULE__, dir, opts)

  @doc "Forgets the counterexample of a property that passed."
  def passed(server \\ PropCheck.CounterStrike, mfa), do: GenServer.call(server, {:passed, mfa})

  @impl true
  def init(dir) do
    File.mkdir_p!(dir)
    sweep(dir)

    # Of two runs' counterexamples for one property, this run tries one, the next the other.
    loaded =
      for path <- Path.wildcard(Path.join(dir, "*.ce")),
          {:ok, bytes} <- [File.read(path)],
          {mfa, example} <- [:erlang.binary_to_term(bytes)],
          into: %{},
          do: {mfa, {example, path}}

    {:ok, %{dir: dir, loaded: loaded}}
  end

  @impl true
  def handle_call({:counter_example, mfa}, _from, state) do
    reply =
      case state.loaded do
        %{^mfa => {example, _path}} -> {:ok, example}
        loaded when loaded == %{} -> :none
        _ -> :others
      end

    {:reply, reply, state}
  end

  def handle_call({:add, mfa, example}, _from, state) do
    path = Path.join(state.dir, "#{hash(mfa)}-#{hash(example)}.ce")
    tmp = "#{path}.#{System.pid()}.tmp"
    File.write!(tmp, :erlang.term_to_binary({mfa, example}))
    File.rename!(tmp, path)

    with %{^mfa => {_example, old}} when old != path <- state.loaded, do: File.rm(old)

    {:reply, :ok, state}
  end

  def handle_call({:passed, mfa}, _from, state) do
    with %{^mfa => {_example, path}} <- state.loaded, do: File.rm(path)
    {:reply, :ok, state}
  end

  defp hash(term),
    do: :crypto.hash(:sha256, :erlang.term_to_binary(term)) |> Base.encode16(case: :lower)

  defp sweep(dir) do
    before = System.os_time(:second) - @stale_seconds

    for tmp <- Path.wildcard(Path.join(dir, "*.tmp")),
        {:ok, %{mtime: mtime}} <- [File.stat(tmp, time: :posix)],
        mtime < before,
        do: File.rm(tmp)
  end

  defmodule Formatter do
    @moduledoc "Tells the store which properties passed."

    use GenServer

    @impl true
    def init(_opts), do: {:ok, nil}

    @impl true
    def handle_cast({:test_finished, %ExUnit.Test{state: nil} = test}, state) do
      HalC2.Prop.CounterExamples.passed({test.module, test.name, []})
      {:noreply, state}
    end

    def handle_cast(_event, state), do: {:noreply, state}
  end
end

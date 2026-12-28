defmodule HalC2.Claude.TaskOutput do
  @moduledoc """
  Shows what a command of Claude's prints while it runs. Claude Code reports a command's
  output only when it ends, but writes it as it comes to a file in its temp folder:
  `<temp>/claude-<uid>/<project>/<session>/tasks/<task>.output`.

  One process follows one command's file (`HalC2.Claude.FileTail`) into the output the MC
  keeps of a running command (`HalC2.Orchestration.CommandTail`), until the runtime that
  started it stops it (`stop/1`) or goes, or the command has ended. That layout is Claude
  Code's own and may change: with no file found there is no live output, and the command
  still ends with the output Claude reports.
  """

  use GenServer

  alias HalC2.Claude.FileTail
  alias HalC2.Orchestration.CommandTail
  alias HalC2.StreamState

  @poll_ms 250
  # Looks for the file before giving up: Claude may never write one.
  @looks 40
  # Quiet reads between checks that the command still runs.
  @quiet 20
  @id ~r/\A[A-Za-z0-9_-]{1,128}\z/

  @doc """
  The folder a Claude started with `env` over the MC's own environment, at `cwd`, keeps its
  sessions' output under. Nil on Windows, where it has no user id to name it by. As in
  Claude Code, its macOS build falls back to `/tmp` whatever `TMPDIR` says.
  """
  @spec root(Enumerable.t(), Path.t() | nil, {atom, atom}) :: Path.t() | nil
  def root(env, cwd, os \\ :os.type())
  def root(_env, _cwd, {:win32, _}), do: nil

  def root(env, cwd, {_, os}) do
    env = Enum.to_list(env || [])
    chosen = String.trim(value(env, "CLAUDE_CODE_TMPDIR") || "")

    fallback =
      if os == :darwin,
        do: "/tmp",
        else: Enum.find_value(~w(TMPDIR TMP TEMP), "/tmp", &value(env, &1))

    base = if chosen == "", do: fallback, else: chosen
    Path.join(Path.expand(base, cwd || File.cwd!()), "claude-#{uid()}")
  end

  defp uid do
    case File.stat("/proc/self") do
      {:ok, %{uid: uid}} -> uid
      _ -> HalC2.Service.uid()
    end
  end

  # A launch's variable wins over the MC's, one it unsets or empties too.
  defp value(env, name) do
    value =
      case for {^name, value} <- env, do: value do
        [] -> System.get_env(name)
        values -> List.last(values)
      end

    if value not in [nil, "", false], do: to_string(value)
  end

  @doc """
  Follows the output of task `task` of session `session` as the output of the thread's turn
  item `item`. `:error` when either id could not name a file of Claude's.
  """
  @spec start(Path.t(), String.t(), String.t(), {String.t(), String.t()}) ::
          {:ok, pid} | :error
  def start(root, session, task, {thread, item}) do
    if is_binary(root) and named?(session) and named?(task) and CommandTail.running?() do
      state = %{
        root: root,
        session: session,
        task: task,
        thread: thread,
        item: item,
        owner: self(),
        tail: nil,
        looks: 0,
        quiet: 0
      }

      GenServer.start(__MODULE__, state)
    else
      :error
    end
  end

  defp named?(id), do: is_binary(id) and id =~ @id

  @doc "Reads the file once more and ends: what the command printed last is in its output."
  @spec stop(pid) :: :ok
  def stop(pid) do
    GenServer.call(pid, :stop)
  catch
    # It had ended by itself, or is slower than the command's end can wait for.
    :exit, _ -> :ok
  end

  @impl true
  def init(state) do
    Process.monitor(state.owner)
    {:ok, state, {:continue, :read}}
  end

  @impl true
  def handle_continue(:read, state), do: next(read(state))

  @impl true
  def handle_info(:read, state), do: next(read(state))
  def handle_info({:DOWN, _, :process, _, _}, state), do: {:stop, :normal, state}
  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def handle_call(:stop, _from, state) do
    read(state)
    {:stop, :normal, :ok, state}
  end

  defp next(:ended), do: {:stop, :normal, nil}

  defp next(state) do
    wait = Application.get_env(:hal_c2, :claude_output_poll_ms, @poll_ms)
    Process.send_after(self(), :read, wait)
    {:noreply, state}
  end

  defp read(%{tail: nil, looks: @looks}), do: :ended

  defp read(%{tail: nil} = state) do
    case file(state) do
      nil -> %{state | looks: state.looks + 1}
      path -> read(%{state | tail: FileTail.new(path)})
    end
  end

  defp read(state) do
    {text, tail} = FileTail.read(state.tail)
    state = %{state | tail: tail}

    cond do
      text != "" -> if shown?(state, text), do: %{state | quiet: 0}, else: :ended
      state.quiet < @quiet -> %{state | quiet: state.quiet + 1}
      shown?(state, "") -> %{state | quiet: 0}
      true -> :ended
    end
  end

  # Adds `text` to the command's output while the thread shows it running.
  defp shown?(%{thread: thread, item: item}, text) do
    HalC2.Streams.transact(thread, :thread, fn stream ->
      case StreamState.fetch(stream, "turn-item", item) do
        %{"status" => "running"} when text == "" ->
          {[], true}

        %{"status" => "running"} ->
          size = CommandTail.append(thread, item, text)
          {[{"turn-item", item, %{"s" => %{"outputSize" => size}}}], true}

        _ ->
          {[], false}
      end
    end)
  end

  # Claude names the project's folder after its working directory in a way of its own, so the
  # session is looked for in each. The folder must be this user's: another could have made
  # it first in a shared temp folder.
  defp file(%{root: root} = state) do
    with {:ok, %{type: :directory, uid: uid}} <- File.lstat(root),
         true <- Path.basename(root) == "claude-#{uid}",
         {:ok, projects} <- File.ls(root) do
      projects
      |> Enum.map(&Path.join([root, &1, state.session, "tasks", "#{state.task}.output"]))
      |> Enum.find(&match?({:ok, %{type: :regular}}, File.lstat(&1)))
    else
      _ -> nil
    end
  end
end

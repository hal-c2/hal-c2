defmodule HalC2.LoginShell.Refresh do
  @moduledoc """
  Reads the login shell's `PATH` again while the MC runs, so a tool installed since boot
  is found without a restart (upstream #23610). The folders go into the MC's own
  environment, which everything it starts afterwards inherits; programs already running
  keep theirs.

  One read at a time: a caller arriving while one runs waits for that one. The shell is
  asked once, for at most `HalC2.LoginShell.timeout/0`, without boot's second attempt.
  A shell that fails, prints no environment or runs out of time leaves `PATH` as it was.
  """

  use GenServer

  alias HalC2.LoginShell

  @doc """
  `opts`: `:name`, `:read` (a function giving the login shell's `PATH` or nil, default
  the real shell) and `:variable` (the variable the folders go into, default `PATH`).
  """
  def start_link(opts),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @doc """
  Returns once `PATH` holds what a read of the login shell gave. Does nothing when
  `config :hal_c2, login_shell: false`, or where no refresher runs.
  """
  def refresh(server \\ __MODULE__) do
    if Application.get_env(:hal_c2, :login_shell, true) and GenServer.whereis(server),
      do: GenServer.call(server, :refresh, :infinity),
      else: :ok
  end

  @impl true
  def init(opts) do
    {:ok,
     %{
       # No read is the real one (`start/1`): a stored anonymous fun would point
       # into the code a hot load purges.
       read: Keyword.get(opts, :read),
       variable: Keyword.get(opts, :variable, "PATH"),
       waiting: []
     }}
  end

  # A state from before the read had a default holds an anonymous fun of the
  # code this load purges; calling it would crash the server.
  @impl true
  def code_change(_old, state, _extra),
    do: {:ok, Map.put(state, :read, HalC2.Upgrade.kept_fun(state[:read]))}

  @impl true
  def handle_call(:refresh, from, %{waiting: waiting} = state) do
    if waiting == [], do: start(state)
    {:noreply, %{state | waiting: [from | waiting]}}
  end

  # A read that crashed ends here too: its callers go on with the PATH there was.
  @impl true
  def handle_info({:DOWN, _, :process, _, _}, state) do
    for from <- state.waiting, do: GenServer.reply(from, :ok)
    {:noreply, %{state | waiting: []}}
  end

  # A process of its own, so the server goes on taking callers while the shell starts.
  defp start(%{read: read, variable: variable}) do
    read = read || (&read_path/0)

    spawn_monitor(fn ->
      if path = read.() do
        current = System.get_env(variable)
        merged = LoginShell.join_path(path, current)
        if merged != "" and merged != current, do: System.put_env(variable, merged)
      end
    end)
  end

  # What boot would add, asked of the shell with the environment the user's programs get.
  defp read_path do
    HalC2.Subprocess.Env.clean()
    |> LoginShell.changes(retry_timeout: nil)
    |> Enum.find_value(fn {name, value} -> String.upcase(name) == "PATH" && value end)
  end
end

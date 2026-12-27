defmodule HalC2.Acp.Discovery do
  @moduledoc """
  Asking an agent for its sign-in methods, which an agent may never answer and a thread
  may need out of the way.

  `run/2` bounds the asking as a whole. A registry agent being asked also gives way to a
  thread that starts it (`interrupt/1`): two processes of one agent can wait on the same
  login file or port, and the thread's is the one the user waits for. Every instance of
  one agent counts, as they share its login (`HalC2.ProviderAuth.login_key/1`).
  """

  @registry HalC2.ProviderAuth.Registry

  @doc """
  What `fun` answers. `{:error, :timeout}` when it takes longer than an agent gets to
  answer (`:acp_initialize_timeout`), and `{:error, :interrupted}` when a thread started
  the agent meanwhile. `fun` runs in a process of its own, stopped in both cases, and an
  agent it started stops with it.
  """
  @spec run(String.t(), (-> result)) :: result | {:error, :timeout | :interrupted}
        when result: term
  def run(instance, fun) do
    key = {:reading, self()}
    listed? = registry_agent?(instance) and list(key, instance)

    try do
      await(Task.async(fun), Application.get_env(:hal_c2, :acp_initialize_timeout, 30_000))
    after
      if listed?, do: unlist(key)
    end
  end

  @doc "Stops the reads of the sign-in methods of the registry agent `instance` runs."
  @spec interrupt(String.t()) :: :ok
  def interrupt(instance) do
    if registry_agent?(instance) do
      login = HalC2.Acp.Auth.login_key(instance)
      readers = [{{{:reading, :"$1"}, :_, :"$2"}, [{:"=:=", :"$2", {:const, login}}], [:"$1"]}]
      for reader <- select(readers), do: send(reader, {__MODULE__, :interrupt})
    end

    :ok
  end

  defp await(task, timeout) do
    receive do
      {ref, result} when ref == task.ref ->
        Process.demonitor(ref, [:flush])
        result

      {:DOWN, ref, :process, _pid, reason} when ref == task.ref ->
        exit(reason)

      {__MODULE__, :interrupt} ->
        Task.shutdown(task, :brutal_kill)
        {:error, :interrupted}
    after
      timeout ->
        Task.shutdown(task, :brutal_kill)
        {:error, :timeout}
    end
  end

  # Without the sign-in services (a teardown) there is no one to be interrupted by.
  defp list(key, instance) do
    match?({:ok, _}, Registry.register(@registry, key, HalC2.Acp.Auth.login_key(instance)))
  rescue
    ArgumentError -> false
  end

  # An interrupt that came as the read ended is not the next one's.
  defp unlist(key) do
    Registry.unregister(@registry, key)

    receive do
      {__MODULE__, :interrupt} -> :ok
    after
      0 -> :ok
    end
  rescue
    ArgumentError -> :ok
  end

  defp select(spec) do
    Registry.select(@registry, spec)
  rescue
    ArgumentError -> []
  end

  defp registry_agent?(instance), do: HalC2.Acp.driver(instance) == "acpRegistry"
end

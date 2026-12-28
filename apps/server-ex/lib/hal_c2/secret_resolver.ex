defmodule HalC2.SecretResolver do
  @moduledoc """
  Reads the secret references settings hold (`HalC2.SecretProviders`) and holds what
  it read, so nothing that runs a provider waits on a vault or asks it twice.

  A reference is read once, when settings first name it, in the background: the MC
  starts without waiting on a locked vault, and until the read ends the reference is
  `:reading`. What a read gets, a value or the reason it failed, is held until the user
  asks for it again: `reload/1` (a refresh in Settings) and `check/1` (the Settings
  check button). Nothing else reads again: usage polling, reconnects, model lists and
  settings saves take what is held, so a locked vault is not asked on every change. A
  fresh read that fails keeps a value that worked. A provider whose kind or config
  changes is read anew, and references settings no longer name are forgotten. Both
  name the instances whose values the read changed, for their caller to start again
  (`HalC2.Environment`).

  1Password is read with its `op` CLI: one `op inject` for the references of one
  account, falling back to one `op read` each when that fails, each bounded by 45
  seconds. Readers look values up in a table, never through this process; watchers of
  settings hear `{:hal_c2_providers_changed, mc}` (`HalC2.Settings.notify_providers/0`)
  when a read changes what is held, and the usage limit sources are read again when a
  plugin keeps one of the references read, or lost one with its secret provider.
  """
  use GenServer

  require Logger

  @table __MODULE__
  @timeout 45_000

  @type status :: {:ok, String.t()} | {:error, String.t()} | :reading | :unknown

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc """
  What is held for `reference` under its provider's current config: its value, why it
  could not be read, `:reading`, or `:unknown` when it was never asked for.
  """
  @spec status(map, map | nil) :: status
  def status(reference, settings \\ nil) do
    settings = settings || settings()
    key = key(reference)

    case :ets.lookup(@table, key) do
      [{^key, source, held}] ->
        if source == HalC2.SecretProviders.source(settings, reference), do: held, else: :reading

      [] ->
        :unknown
    end
  rescue
    ArgumentError -> :unknown
  end

  @doc "The value held for `reference`, or nil."
  def value(reference) do
    case status(reference) do
      {:ok, value} -> value
      _ -> nil
    end
  end

  @doc """
  Why an instance cannot run yet for want of its secrets: `{:reading, message}` while
  one of its references is being read, `{:error, message}` when one could not be, else
  nil.
  """
  def instance_issue(instance, settings \\ nil) do
    settings = settings || settings()

    statuses =
      for {^instance, ref} <- HalC2.SecretProviders.references(settings),
          do: {ref, status(ref, settings)}

    cond do
      Enum.any?(statuses, fn {_ref, status} -> status in [:reading, :unknown] end) ->
        {:reading, "Reading secrets…"}

      failed = Enum.find(statuses, &match?({_ref, {:error, _}}, &1)) ->
        {_ref, {:error, message}} = failed
        {:error, message}

      true ->
        nil
    end
  end

  @doc """
  Reads again the references of `instances` (`:all` for every one settings hold) and
  returns, once the read ends, the instances whose values it changed
  (`HalC2.SecretProviders.readers/2`), whichever asked. A read that fails keeps the
  value held before.
  """
  @spec reload(:all | [String.t()]) :: [String.t()]
  def reload(instances \\ :all) do
    settings = settings()

    refs =
      for {instance, ref} <- HalC2.SecretProviders.references(settings),
          instances == :all or instance in instances,
          uniq: true,
          do: ref

    if refs == [], do: [], else: read_fresh(refs)
  end

  @doc """
  Reads `reference` fresh, as the Settings check does: `{:ok, changed}` when it could be
  read (and it is then held), with the instances whose value that changed, else
  `{:error, message}`. The value never leaves the MC.
  """
  @spec check(map) :: {:ok, [String.t()]} | {:error, String.t()}
  def check(reference) do
    changed = read_fresh([reference])

    case :ets.lookup(@table, {:fresh, key(reference)}) do
      [{_, :ok}] -> {:ok, changed}
      _ -> {:error, failure(settings(), reference)}
    end
  end

  @doc """
  Reads `reference` here and now, holding nothing: for a value that goes to a private
  file of its own rather than to what a provider runs with (a secret card answered with
  a reference, `HalC2.Orchestration.SecretRequests`). `{:ok, value}`, or `{:error,
  message}` with the reason for the user. Bounded like every other read; the caller
  waits for it.
  """
  @spec read_once(map) :: {:ok, String.t()} | {:error, String.t()}
  def read_once(reference) do
    settings = settings()
    source = HalC2.SecretProviders.source(settings, reference)
    [{_ref, {_source, result}}] = read([{reference, source}], settings)
    result
  end

  # A fresh read of `refs`: the instances that read one whose held value it changed.
  defp read_fresh(refs) do
    changed = GenServer.call(__MODULE__, {:read, refs}, :infinity)
    if changed == [], do: [], else: HalC2.SecretProviders.readers(settings(), changed)
  end

  @doc "Returns once no read is running: a drain for tests and for `reload/1`'s callers."
  def await_idle, do: GenServer.call(__MODULE__, :await_idle, :infinity)

  @impl true
  def init(_opts) do
    :ets.new(@table, [:named_table, :protected, :set, read_concurrency: true])
    HalC2.Settings.watch(self())
    # `kept`: the references plugins kept when settings were last seen.
    {:ok, %{tasks: %{}, idle: [], kept: []}, {:continue, :sync}}
  end

  @impl true
  def handle_continue(:sync, state), do: {:noreply, sync(state, settings())}

  @impl true
  def handle_call({:read, refs}, from, state),
    do: {:noreply, start_read(state, settings(), refs, true, from)}

  def handle_call(:await_idle, from, state) do
    if state.tasks == %{},
      do: {:reply, :ok, state},
      else: {:noreply, %{state | idle: [from | state.idle]}}
  end

  @impl true
  def handle_info({:hal_c2_settings, _mc, settings}, state), do: {:noreply, sync(state, settings)}

  def handle_info({:secrets_read, tag, results}, %{tasks: tasks} = state)
      when is_map_key(tasks, tag) do
    {%{fresh: fresh, from: from, monitor: monitor}, tasks} = Map.pop(tasks, tag)
    Process.demonitor(monitor, [:flush])
    settings = settings()
    # The references for which what is held changed, and those whose value did.
    {held, values} =
      Enum.reduce(results, {[], []}, fn {ref, _} = result, {held, values} ->
        before = held_value(ref, settings)
        held = if hold(settings, result, fresh), do: [ref | held], else: held
        {held, if(held_value(ref, settings) == before, do: values, else: [ref | values])}
      end)

    if from, do: GenServer.reply(from, values)
    if held != [], do: notify(settings, held)
    {:noreply, idle(%{state | tasks: tasks})}
  end

  def handle_info({:DOWN, monitor, :process, _pid, reason}, %{tasks: tasks} = state)
      when reason != :normal do
    case Enum.find(tasks, fn {_tag, task} -> task.monitor == monitor end) do
      {tag, task} ->
        {:noreply, read_failed(%{state | tasks: Map.delete(tasks, tag)}, task, reason)}

      nil ->
        {:noreply, state}
    end
  end

  def handle_info(_message, state), do: {:noreply, state}

  # A read that crashed fails its references, keeping values that worked.
  defp read_failed(state, %{refs: refs, from: from}, reason) do
    Logger.warning("reading secrets failed: #{inspect(reason)}")
    settings = settings()

    for ref <- refs do
      source = HalC2.SecretProviders.source(settings, ref)
      hold(settings, {ref, {source, {:error, failure(settings, ref)}}}, true)
    end

    # A failed read changes no value: it keeps one that worked.
    if from, do: GenServer.reply(from, [])
    notify(settings, refs)
    idle(state)
  end

  # Reads what settings name and nothing holds yet, and forgets what they no longer name.
  defp sync(state, settings) do
    refs = settings |> HalC2.SecretProviders.references() |> Enum.map(&elem(&1, 1)) |> Enum.uniq()
    keys = MapSet.new(refs, &key/1)

    for {key, _source, _held} <- :ets.tab2list(@table), not MapSet.member?(keys, key) do
      :ets.delete(@table, key)
      :ets.delete(@table, {:fresh, key})
    end

    reading = state.tasks |> Map.values() |> Enum.flat_map(& &1.refs) |> MapSet.new(&key/1)

    state = lost(state, settings)

    missing =
      Enum.filter(refs, fn ref ->
        not MapSet.member?(reading, key(ref)) and
          status(ref, settings) in [:unknown, :reading]
      end)

    if missing == [], do: state, else: start_read(state, settings, missing, false, nil)
  end

  # Removing a secret provider clears the references plugins kept to it, which no read
  # ends for: a source shown from one is read again to say so.
  defp lost(state, settings) do
    kept = plugins_keys(settings)
    providers = settings["secretProviders"] || %{}

    if Enum.any?(state.kept -- kept, fn {provider, _} -> not is_map_key(providers, provider) end),
      do: refresh_sources()

    %{state | kept: kept}
  end

  defp start_read(state, settings, refs, fresh, from) do
    # What a read not yet held stands at, under the config it is read with.
    for ref <- refs, status(ref, settings) in [:unknown, :reading] do
      :ets.insert(@table, {key(ref), HalC2.SecretProviders.source(settings, ref), :reading})
    end

    sources = for ref <- refs, do: {ref, HalC2.SecretProviders.source(settings, ref)}
    {parent, tag} = {self(), make_ref()}

    {_pid, monitor} =
      spawn_monitor(fn -> send(parent, {:secrets_read, tag, read(sources, settings)}) end)

    task = %{refs: refs, fresh: fresh, from: from, monitor: monitor}
    %{state | tasks: Map.put(state.tasks, tag, task)}
  end

  # Holds one read's result; whether what is held changed. A fresh read that fails
  # keeps a value that worked under the same config.
  defp hold(settings, {ref, {source, result}}, fresh) do
    key = key(ref)
    :ets.insert(@table, {{:fresh, key}, if(match?({:ok, _}, result), do: :ok, else: :error)})

    held =
      case :ets.lookup(@table, key) do
        [{^key, ^source, held}] -> held
        _ -> nil
      end

    kept = fresh and match?({:error, _}, result) and match?({:ok, _}, held)

    cond do
      # Settings moved on while it was read: the read is for a source no longer used.
      source != HalC2.SecretProviders.source(settings, ref) -> false
      kept -> false
      held == result -> false
      true -> :ets.insert(@table, {key, source, result})
    end
  end

  defp held_value(ref, settings) do
    case status(ref, settings) do
      {:ok, value} -> value
      _ -> nil
    end
  end

  defp idle(%{tasks: tasks, idle: waiting} = state) when tasks == %{} and waiting != [] do
    Enum.each(waiting, &GenServer.reply(&1, :ok))
    %{state | idle: []}
  end

  defp idle(state), do: state

  # --- reading -------------------------------------------------------------------

  # One read per provider config: `[{ref, {source, {:ok, value} | {:error, message}}}]`.
  defp read(sources, settings) do
    sources
    |> Enum.group_by(&elem(&1, 1), &elem(&1, 0))
    |> Enum.flat_map(fn {source, refs} ->
      results =
        case source do
          %{"kind" => "one_password", "config" => %{"account" => account}} ->
            one_password(account, Enum.map(refs, & &1["reference"]))

          _ ->
            %{}
        end

      for ref <- refs do
        result =
          case results[ref["reference"]] do
            value when is_binary(value) and value != "" -> {:ok, value}
            _ -> {:error, failure(settings, ref)}
          end

        {ref, {source, result}}
      end
    end)
  end

  defp one_password(account, [reference]), do: %{reference => op_read(account, reference)}

  defp one_password(account, references) do
    references = Enum.uniq(references)
    # The separator has no newline: what `op inject` does to line ends cannot move it.
    separator = "--hal-c2-#{Base.encode16(:crypto.strong_rand_bytes(12))}--"
    template = Enum.map_join(references, &"{{ #{&1} }}#{separator}")

    with {:ok, %{code: 0, stdout: out}} <-
           op(["--cache=false", "inject", "--account=#{account}"], input: template),
         parts = String.split(out, separator),
         true <- length(parts) == length(references) + 1 do
      references |> Enum.zip(parts) |> Map.new()
    else
      _ -> Map.new(references, &{&1, op_read(account, &1)})
    end
  end

  defp op_read(account, reference) do
    case op(["--cache=false", "read", "--account=#{account}", "--no-newline", reference]) do
      {:ok, %{code: 0, stdout: value}} -> value
      _ -> nil
    end
  end

  defp op(args, opts \\ []), do: HalC2.Command.run("op", args, [timeout: @timeout] ++ opts)

  defp failure(settings, ref) do
    "Could not read the credential from the secret provider " <>
      "\"#{HalC2.SecretProviders.label(settings, ref["provider"])}\". " <>
      "Unlock or fix it in Settings, then try again."
  end

  defp key(%{"provider" => provider, "reference" => reference}), do: {provider, reference}

  defp plugins_keys(settings),
    do: for({{:plugin, _id}, ref} <- HalC2.SecretProviders.references(settings), do: key(ref))

  defp refresh_sources, do: HalC2.UsageLimitSources.refresh_async()

  defp notify(settings, refs) do
    kept = plugins_keys(settings)
    if Enum.any?(refs, &(key(&1) in kept)), do: refresh_sources()
    HalC2.Settings.notify_providers()
  catch
    :exit, _ -> :ok
  end

  defp settings do
    HalC2.Settings.settings() || %{}
  catch
    :exit, _ -> %{}
  end
end

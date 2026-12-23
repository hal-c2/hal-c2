defmodule HalC2.PullRequests.Held do
  @moduledoc """
  Pull request previews read a moment ago (`pullRequests.preview`).

  A preview is held for 15 seconds, whether it was read on its own or cut from a full
  details read (`put_detail/4`); the newer of the two answers. Keys are
  `{host, repository, number, project_id}`, with host and repository lowercase.
  `forget/2,3` drops a pull request's or a repository's entries, `forget_all/0` every
  one. A read started before a forget must not put back what it read, so a reader
  takes a token first (`lookup/2`, `token/0`) and passes it to the put, which is
  dropped if anything was forgotten since. Times are milliseconds from the caller's
  clock.
  """

  use GenServer

  @ttl 15_000

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc """
  The preview held for `key` at `now`: `{:ok, preview}`, or `{:miss, token}`.
  """
  def lookup(key, now), do: call({:lookup, key, now}, {:miss, nil})

  @doc "A token for a read about to start (see the moduledoc)."
  def token, do: call(:token, nil)

  @doc "Holds `preview`, read for `key` at `now`, unless forgotten since `token`."
  def put_preview(key, preview, now, token),
    do: call({:put, :previews, key, preview, now, token}, :ok)

  @doc "Holds the preview cut from a full details read of `key` at `now`."
  def put_detail(key, preview, now, token),
    do: call({:put, :details, key, preview, now, token}, :ok)

  @doc "Drops what is held of pull request `number` of `repository` on `host`, or of all its pull requests."
  def forget(host, repository, number \\ nil),
    do: call({:forget, lower(host), lower(repository), number}, :ok)

  def forget_all, do: call(:forget_all, :ok)

  @doc "Whether anything is held, so a caller can skip working out what to forget."
  def holding?, do: call(:holding?, false)

  # Holding is only a saving: with the service down, nothing is held and every read
  # asks the host.
  defp call(message, down) do
    if GenServer.whereis(__MODULE__), do: GenServer.call(__MODULE__, message), else: down
  catch
    :exit, _ -> down
  end

  @impl true
  def init(nil), do: {:ok, %{previews: %{}, details: %{}, epoch: 0}}

  @impl true
  def handle_call({:lookup, key, now}, _from, state) do
    held =
      [state.previews[key], state.details[key]]
      |> Enum.filter(fn entry -> entry && now - elem(entry, 0) <= @ttl end)
      |> Enum.max_by(&elem(&1, 0), fn -> nil end)

    reply =
      case held do
        {_at, preview} -> {:ok, preview}
        nil -> {:miss, state.epoch}
      end

    {:reply, reply, prune(state, now)}
  end

  def handle_call(:token, _from, state), do: {:reply, state.epoch, state}

  def handle_call({:put, table, key, preview, now, token}, _from, state) do
    state =
      if token == state.epoch,
        do: Map.update!(state, table, &Map.put(&1, key, {now, preview})),
        else: state

    {:reply, :ok, state}
  end

  def handle_call({:forget, host, repository, number}, _from, state) do
    keep = fn {{h, r, n, _}, _} -> not (h == host and r == repository and number in [nil, n]) end

    {:reply, :ok,
     %{
       state
       | previews: Map.filter(state.previews, keep),
         details: Map.filter(state.details, keep),
         epoch: state.epoch + 1
     }}
  end

  def handle_call(:forget_all, _from, state),
    do: {:reply, :ok, %{state | previews: %{}, details: %{}, epoch: state.epoch + 1}}

  def handle_call(:holding?, _from, state),
    do: {:reply, state.previews != %{} or state.details != %{}, state}

  defp lower(nil), do: ""
  defp lower(text), do: String.downcase(text)

  # Entries past their time are dropped on the next lookup, so the maps only hold what
  # was read in the last few seconds.
  defp prune(state, now) do
    fresh = fn {_, {at, _}} -> now - at <= @ttl end

    %{
      state
      | previews: Map.filter(state.previews, fresh),
        details: Map.filter(state.details, fresh)
    }
  end
end

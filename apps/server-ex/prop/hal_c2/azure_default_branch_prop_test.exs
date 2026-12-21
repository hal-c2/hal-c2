defmodule HalC2.AzureDefaultBranchPropTest do
  @moduledoc """
  `HalC2.SourceControl.AzureDefaultBranch.ask/3`, the default branch lookup behind
  Azure DevOps status reads, against a model of a cache and the reads in flight, for
  several repositories whose lookups overlap and interleave. The read is a fake the
  property answers by hand.

  - At most one read runs per repository: a lookup while one runs starts no other.
  - A lookup with nothing held and nothing running starts exactly one read.
  - A caller gets the answer held for its repository, at once whatever its wait; else
    the answer of the read it started if that came within its wait; else nil, within
    its wait.
  - Every answer is held for its own repository and no other, however the reads for
    different repositories finish, and forgetting drops them all.
  """

  use ExUnit.Case, async: false
  use PropCheck

  alias HalC2.PullRequests.Identities
  alias HalC2.SourceControl.AzureDefaultBranch

  @keys [
    {"https://dev.azure.com/acme", "shop", "web"},
    {"https://dev.azure.com/acme", "shop", "api"},
    {"https://other.visualstudio.com", "shop", "web"}
  ]

  # Far longer than a case runs: a caller with it waits for the read it started.
  @long 30_000
  # How late past its wait a caller may answer nil, for scheduling on a busy machine.
  @slack 2_000
  # How long a message the model expects may take before the property fails.
  @expect 10_000

  property "lookups across repositories share one read each and keep each answer its own" do
    forall ops <-
             list(
               frequency([
                 {5, {:lookup, elements(@keys), elements([0, 50, @long])}},
                 {4, {:answer, elements(@keys), elements([:branch, :none])}},
                 {1, :forget}
               ])
             ) do
      Identities.forget()

      {model, failure} =
        Enum.reduce_while(ops, {%{cache: %{}, flight: %{}, n: 0}, nil}, fn op, {model, nil} ->
          case step(model, op) do
            {:ok, model} -> {:cont, {model, nil}}
            {:error, why} -> {:halt, {model, {op, why}}}
            {:error, why, model} -> {:halt, {model, {op, why}}}
          end
        end)

      # Every read still running is answered, so no lock or process outlives the case:
      # checked as any answer while the case holds, else only released, and a failed
      # one stops none of the others.
      failure =
        Enum.reduce(model.flight, failure, fn {key, read}, failure ->
          if failure do
            send(read.pid, {:answer, nil})
            failure
          else
            case step(model, {:answer, key, :none}) do
              {:ok, _model} -> nil
              {:error, why} -> {{:cleanup, key}, why}
            end
          end
        end)

      Identities.forget()

      is_nil(failure) |> when_fail(IO.puts("failed at: #{inspect(failure)}"))
    end
  end

  defp step(model, {:lookup, key, wait}) do
    tag = make_ref()
    me = self()

    read = fn ->
      send(me, {:reading, tag, self()})

      # Every read is answered before its case ends; one left behind gives up.
      receive do
        {:answer, answer} -> answer
      after
        2 * @long -> nil
      end
    end

    spawn(fn ->
      started = System.monotonic_time(:millisecond)
      answer = AzureDefaultBranch.ask(key, read, wait)
      send(me, {:reply, tag, answer, System.monotonic_time(:millisecond) - started})
    end)

    cond do
      Map.has_key?(model.cache, key) ->
        with {:ok, answer, _} <- reply(tag),
             true <- answer == model.cache[key] || {:error, {:held, answer}},
             do: no_read(model, tag)

      Map.has_key?(model.flight, key) ->
        with {:ok, nil, took} <- reply(tag),
             true <- took <= wait + @slack || {:error, {:late, took}},
             do: no_read(model, tag)

      true ->
        with {:ok, pid} <- reading(tag) do
          # Held before its caller is checked, so a failed case still releases it.
          model = put_in(model, [:flight, key], %{pid: pid, monitor: Process.monitor(pid)})

          case started_reply(tag, wait) do
            {:ok, waiter} -> {:ok, put_in(model, [:flight, key, :waiter], waiter)}
            {:error, why} -> {:error, why, model}
          end
        end
    end
  end

  defp step(model, {:answer, key, kind}) do
    case model.flight[key] do
      nil ->
        {:ok, model}

      %{pid: pid, monitor: monitor, waiter: waiter} ->
        answer = if kind == :branch, do: "#{elem(key, 2)}@#{elem(key, 0)}##{model.n}"
        send(pid, {:answer, answer})

        with :ok <- waiter_gets(waiter, answer),
             :ok <- down(monitor) do
          {:ok,
           %{
             model
             | cache: Map.put(model.cache, key, answer),
               flight: Map.delete(model.flight, key),
               n: model.n + 1
           }}
        end
    end
  end

  defp step(model, :forget) do
    Identities.forget()
    {:ok, %{model | cache: %{}}}
  end

  # The caller that started a read: one with a long wait is still waiting on it; one
  # with a short wait has answered nil within it.
  defp started_reply(tag, @long), do: {:ok, tag}

  defp started_reply(tag, wait) do
    case reply(tag) do
      {:ok, nil, took} when took <= wait + @slack -> {:ok, nil}
      {:ok, answer, took} -> {:error, {:short_wait, answer, took}}
      error -> error
    end
  end

  defp waiter_gets(nil, _answer), do: :ok

  defp waiter_gets(tag, answer) do
    case reply(tag) do
      {:ok, ^answer, _} -> :ok
      {:ok, other, _} -> {:error, {:waiter_got, other}}
      error -> error
    end
  end

  # The caller's answer, or a read it started where the model says none may start.
  defp reply(tag) do
    receive do
      {:reply, ^tag, answer, took} -> {:ok, answer, took}
      {:reading, ^tag, pid} -> second_read(pid)
    after
      @expect -> {:error, :no_reply}
    end
  end

  defp reading(tag) do
    receive do
      {:reading, ^tag, pid} -> {:ok, pid}
    after
      @expect -> {:error, :no_read}
    end
  end

  # A read the caller started where none may start. A caller with a long wait shows one
  # at once (it waits on that read instead of answering); a short wait's shows here if
  # it was quick enough.
  defp no_read(model, tag) do
    receive do
      {:reading, ^tag, pid} -> second_read(pid)
    after
      0 -> {:ok, model}
    end
  end

  # A read the model has no place for, released at once so it outlives nothing.
  defp second_read(pid) do
    send(pid, {:answer, nil})
    {:error, :second_read}
  end

  defp down(monitor) do
    receive do
      {:DOWN, ^monitor, :process, _, _} -> :ok
    after
      @expect -> {:error, :read_lingers}
    end
  end
end

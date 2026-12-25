defmodule HalC2.SourceControl.Glab do
  @moduledoc """
  A GitLab host's rate limit for `glab api` (`HalC2.SourceControl.Cli.run/3`): each call
  waits its turn at `HalC2.SourceControl.HostGate`, as a background read unless the user
  asked for it (`HalC2.GitHub.asked/1`), and a limited one says until when.

  `glab api` neither retries a `429` nor says when to ask again, but with `--include` it
  prints the answer's status and headers ahead of the body, on a failure too, so the wait
  is GitLab's own: `Retry-After`, or `RateLimit-Reset`. Its other commands (`glab mr
  view`) sleep through a limit and retry on their own, and tell nothing of it, so a
  background read is a `glab api` call.
  """

  alias HalC2.GitHub
  alias HalC2.SourceControl.HostGate

  # A wait past a day is not believed. GitLab's limits count by the minute or the hour.
  @longest 24 * 60 * 60_000

  @doc """
  Runs `call`, a `glab api --include` to `host` (gitlab.com when nil) returning `{head,
  result}` (`HalC2.GitHub.head/1`), once it may go out. A limit, met or still waited out,
  is `{:error, {:rate_limited, detail}}` with when `host` is asked again.
  """
  def api(host, call) do
    host = String.downcase(host || "gitlab.com")
    kind = if GitHub.asked?(), do: :user, else: :background

    case HostGate.run(host, kind, fn -> outcome(call.()) end, &now/0) do
      {:error, {:rate_limited, until}} when is_integer(until) ->
        {:error, {:rate_limited, paused(host, until)}}

      {:error, {:rate_limited, detail}} ->
        case HostGate.state(host) do
          %{until: until} when is_integer(until) ->
            {:error, {:rate_limited, paused(host, until)}}

          _ ->
            {:error, {:rate_limited, detail}}
        end

      result ->
        result
    end
  end

  # What the gate learns of an answer, and the answer. A limit whose body is only
  # `errors` is not named by what glab says, so its status is taken too.
  defp outcome({%{status: 429, headers: headers}, result}) do
    detail =
      case result do
        {:error, {_, detail}} -> detail
        _ -> "GitLab's rate limit was reached."
      end

    {{:limited, wait(headers)}, {:error, {:rate_limited, detail}}}
  end

  defp outcome({_head, {:error, {:rate_limited, _}} = result}), do: {{:limited, nil}, result}
  defp outcome({nil, {:error, _} = result}), do: {:failed, result}
  defp outcome({_head, result}), do: {:answered, result}

  @doc """
  How long a limited answer's `headers` ask to wait (ms), nil when they give no wait to
  believe. A time is counted from the answer's own `Date`, so a wrong clock here does not
  change it, and one already past or more than a day ahead is not believed.
  """
  def wait(headers) do
    system = System.system_time(:millisecond)
    now = GitHub.retry_at(headers["date"], system) || system

    reset =
      case Integer.parse(headers["ratelimit-reset"] || "") do
        {seconds, ""} -> seconds * 1_000
        _ -> nil
      end

    [GitHub.retry_at(headers["retry-after"], now), reset]
    |> Enum.map(&(&1 && &1 - now))
    |> Enum.find(&(&1 in 1..@longest))
  end

  # The gate counts on a clock that never jumps; the time told is the wall's.
  defp paused(host, until),
    do: GitHub.paused(host, System.system_time(:millisecond) + until - now())

  # `:gitlab_clock` (ms) stands in for the monotonic clock in tests.
  defp now,
    do:
      (Application.get_env(:hal_c2, :gitlab_clock) ||
         fn -> System.monotonic_time(:millisecond) end).()
end

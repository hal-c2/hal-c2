defmodule HalC2.Prop.PushedWorld do
  @moduledoc """
  The GitHub of `HalC2.FlowPushedClusterPropTest`: one repository's pull requests,
  each with a head commit and when it last changed, and the clock, in an Agent on
  the machine running the property (`home`). Its peer reaches it by name, so both
  machines read one clock, and the GitHub stand-ins they are given count who asks.

  It answers what a look asks for `pushed`: the issues feed from `since`, oldest
  change first and paged, no comments, the open pull requests by when they were
  opened, and one pull request. Anything else raises, so a look asking more shows.
  The functions below `runs/1` run on either machine.
  """

  @doc "The world, started for one case at `start` (unix seconds)."
  def child_spec(start) do
    %{
      id: __MODULE__,
      start:
        {Agent, :start_link, [fn -> %{clock: start, prs: %{}, asks: %{}} end, [name: __MODULE__]]}
    }
  end

  @doc "The clock stand-in reading `home`'s world (`:flow_github_clock`)."
  def clock(home), do: fn -> DateTime.from_unix!(Agent.get({__MODULE__, home}, & &1.clock)) end

  @doc "The GitHub stand-in answering from `home`'s world (`:flow_github_api`)."
  def api(home), do: fn repo, endpoint, _etag -> ask(home, repo, endpoint) end

  @doc "Points this machine's poller at `home`'s world, `per_page` rows a page."
  def install(home, per_page) do
    Application.put_env(:hal_c2, :flow_github_clock, clock(home))
    Application.put_env(:hal_c2, :flow_github_api, api(home))
    Application.put_env(:hal_c2, :flow_github_per_page, per_page)
    Application.put_env(:hal_c2, :flow_github_poll_ms, 3_600_000)
    :ok
  end

  @doc "Moves the clock `seconds` on."
  def tick(seconds), do: Agent.update(__MODULE__, &%{&1 | clock: &1.clock + seconds})

  @doc "The head of pull request `number` after `pushes` pushes."
  def sha(number, pushes), do: "s#{number}x#{pushes}"

  @doc "Opens pull request `number` now."
  def open(number) do
    Agent.update(__MODULE__, fn world ->
      pr = %{
        number: number,
        sha: sha(number, 0),
        pushes: 0,
        created: world.clock,
        updated: world.clock
      }

      %{world | prs: Map.put(world.prs, number, pr)}
    end)
  end

  @doc "Changes pull request `number` now: `:push` moves its head, `:comment` only changes it."
  def change(number, how) do
    Agent.update(__MODULE__, fn world ->
      prs =
        Map.update!(world.prs, number, fn
          pr when how == :push ->
            %{pr | sha: sha(number, pr.pushes + 1), pushes: pr.pushes + 1, updated: world.clock}

          pr ->
            %{pr | updated: world.clock}
        end)

      %{world | prs: prs}
    end)
  end

  @doc "How many times each machine asked GitHub."
  def asks, do: Agent.get(__MODULE__, & &1.asks)

  defp ask(home, repo, endpoint) do
    world = {__MODULE__, home}
    asker = node()
    Agent.update(world, &%{&1 | asks: Map.update(&1.asks, asker, 1, fn n -> n + 1 end)})
    prs = Agent.get(world, & &1.prs)
    %URI{path: path, query: query} = URI.parse(endpoint)
    query = URI.decode_query(query || "")
    page = String.to_integer(query["page"] || "1")
    per_page = String.to_integer(query["per_page"] || "100")

    cond do
      String.ends_with?(path, "/issues/comments") ->
        {:ok, []}

      String.ends_with?(path, "/issues") ->
        {:ok, since, _} = DateTime.from_iso8601(query["since"])
        since = DateTime.to_unix(since)

        rows =
          prs
          |> Map.values()
          |> Enum.filter(&(&1.updated >= since))
          |> Enum.sort_by(&{&1.updated, &1.number})
          |> Enum.slice((page - 1) * per_page, per_page)

        {:ok, Enum.map(rows, &issue(repo, &1))}

      String.ends_with?(path, "/pulls") ->
        "open" = query["state"]

        rows =
          prs
          |> Map.values()
          |> Enum.sort_by(& &1.number)
          |> Enum.slice((page - 1) * per_page, per_page)

        {:ok, Enum.map(rows, &pull(repo, &1))}

      match = Regex.run(~r{/pulls/(\d+)$}, path) ->
        case prs[String.to_integer(List.last(match))] do
          nil -> {:error, "404 Not Found"}
          pr -> {:ok, pull(repo, pr)}
        end

      true ->
        raise "the fake GitHub has no #{endpoint}"
    end
  end

  defp issue(repo, pr) do
    url = "https://github.com/#{repo["owner"]}/#{repo["name"]}/pull/#{pr.number}"

    %{
      "number" => pr.number,
      "title" => "Pull request #{pr.number}",
      "body" => "",
      "state" => "open",
      "created_at" => iso(pr.created),
      "updated_at" => iso(pr.updated),
      "user" => %{"login" => "alice"},
      "labels" => [],
      "html_url" => url,
      "pull_request" => %{"html_url" => url}
    }
  end

  defp pull(repo, pr), do: Map.put(issue(repo, pr), "head", %{"sha" => pr.sha})

  defp iso(unix), do: unix |> DateTime.from_unix!() |> DateTime.to_iso8601()

  @doc """
  The pushes each run of `flow_id` on this machine started for, `"number:sha"`, read
  from its stream's log: a flow keeps only its latest runs.
  """
  def runs(flow_id) do
    HalC2.Store.reduce_stream(
      HalC2.Store.path(),
      HalC2.Flows.stream_id(flow_id),
      0,
      %{},
      fn
        %{kind: "flowRun", entity: run, patch: %{"s" => %{"trigger" => %{"key" => key}}}}, runs ->
          Map.put_new(runs, run, key)

        _event, runs ->
          runs
      end
    )
    |> Enum.sort()
    |> Enum.map(fn {_run, key} ->
      [number, "pushed", sha] = key |> String.split(":") |> Enum.take(-3)
      number <> ":" <> sha
    end)
  end

  @doc "Turns `flow_id` on or off on this machine; whether it is armed after."
  def turn(flow_id, on?) do
    {:ok, _} = HalC2.Flows.set_enabled(flow_id, on?)
    Enum.any?(HalC2.Flows.Live.armed(:github), &(elem(&1, 0) == flow_id))
  end

  @doc "Deletes `flow_id` on this machine."
  def delete(flow_id) do
    HalC2.Flows.delete(flow_id)
    :ok
  end
end

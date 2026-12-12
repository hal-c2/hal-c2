defmodule HalC2.Aws.Billing do
  @moduledoc """
  What the `aws.billing` node may ask AWS: five read-only operations, the least-privilege
  policy a billing reader needs, and nothing else.

    * `ce:GetCostAndUsage` `{timePeriod: {start, end}, granularity, metrics, groupBy?, filter?}`,
      every page (up to 20) of it
    * `ce:GetCostForecast` `{timePeriod: {start, end}, granularity, metric, filter?}`
    * `ce:GetAnomalies` `{dateInterval: {start, end}, maxResults?}`
    * `budgets:ViewBudget` `{accountId?}` (`describe-budgets`), the connection's own account
      when it names none
    * `sts:GetCallerIdentity` `{}`

  A request is `%{"key", "connection", "op", "params"}`. The CLI arguments are built here
  from the structured params, each value encoded as JSON, so no request can name another
  command or flag: `s3 cp` or `secretsmanager get-secret-value` is not a thing it can say.
  `filter` is Cost Explorer's own expression (`Dimensions`, `Tags`, `CostCategories`,
  `And`, `Or`, `Not`), passed on as JSON.

  `answer/4` runs a batch with the connections' credentials (`HalC2.Aws.Cli.env/4`),
  each connection signed in once, and counts the requests it made by operation: Cost
  Explorer charges $0.01 a request.
  """

  alias HalC2.Aws.Cli

  @ops ~w(ce:GetCostAndUsage ce:GetCostForecast ce:GetAnomalies budgets:ViewBudget sts:GetCallerIdentity)
  @granularities ~w(DAILY MONTHLY HOURLY)
  @metrics ~w(AmortizedCost BlendedCost NetAmortizedCost NetUnblendedCost NormalizedUsageAmount
              UnblendedCost UsageQuantity)
  @forecast_metrics ~w(AMORTIZED_COST BLENDED_COST NET_AMORTIZED_COST NET_UNBLENDED_COST
                       UNBLENDED_COST)
  @group_types ~w(DIMENSION TAG COST_CATEGORY)
  @expression_keys ~w(And Or Not Dimensions Tags CostCategories)
  @max_requests 200
  @max_pages 20
  @max_filter 16_384

  @doc "The operations a request may name."
  def ops, do: @ops

  @doc """
  A request checked: `{:ok, %{"key", "connection", "op", "params"}}` or `{:error, why}`.
  The key and connection are strings; the op is one of `ops/0`; the params are what
  that op takes and nothing else.
  """
  def validate(%{"key" => key, "connection" => connection, "op" => op} = request)
      when is_binary(key) and key != "" and is_binary(connection) and connection != "" do
    params = request["params"] || %{}

    cond do
      op not in @ops ->
        {:error, "#{inspect(op)} is not one of #{Enum.join(@ops, ", ")}."}

      not is_map(params) ->
        {:error, "#{key}: params must be an object."}

      true ->
        with {:ok, _args} <- args(op, params) do
          {:ok, %{"key" => key, "connection" => connection, "op" => op, "params" => params}}
        end
    end
  end

  def validate(_request),
    do: {:error, "Each request needs a key, a connection, an op and its params."}

  @doc """
  The `aws` arguments for `op` with `params`, without the page token or the region:
  `{:ok, args}` or `{:error, why}`.
  """
  def args("ce:GetCostAndUsage", params) do
    with {:ok, period} <- period(params, "timePeriod", "Start", "End"),
         {:ok, granularity} <- one_of(params, "granularity", @granularities),
         {:ok, metrics} <- metrics(params["metrics"]),
         {:ok, group_by} <- group_by(params["groupBy"]),
         {:ok, filter} <- filter(params["filter"]) do
      {:ok,
       ["ce", "get-cost-and-usage", "--time-period", JSON.encode!(period)] ++
         ["--granularity", granularity, "--metrics" | metrics] ++
         if(group_by == [], do: [], else: ["--group-by", JSON.encode!(group_by)]) ++
         filter}
    end
  end

  def args("ce:GetCostForecast", params) do
    with {:ok, period} <- period(params, "timePeriod", "Start", "End"),
         {:ok, granularity} <- one_of(params, "granularity", ~w(DAILY MONTHLY)),
         {:ok, metric} <- one_of(params, "metric", @forecast_metrics),
         {:ok, filter} <- filter(params["filter"]) do
      {:ok,
       ["ce", "get-cost-forecast", "--time-period", JSON.encode!(period)] ++
         ["--granularity", granularity, "--metric", metric] ++ filter}
    end
  end

  def args("ce:GetAnomalies", params) do
    with {:ok, interval} <- period(params, "dateInterval", "StartDate", "EndDate") do
      case params["maxResults"] do
        nil ->
          {:ok, ["ce", "get-anomalies", "--date-interval", JSON.encode!(interval)]}

        n when is_integer(n) and n in 1..100 ->
          {:ok,
           ["ce", "get-anomalies", "--date-interval", JSON.encode!(interval)] ++
             ["--max-results", Integer.to_string(n)]}

        _ ->
          {:error, "maxResults: give a number from 1 to 100."}
      end
    end
  end

  def args("budgets:ViewBudget", %{"accountId" => account}) when is_binary(account) do
    if Regex.match?(~r/^\d{12}$/, account),
      do: {:ok, ["budgets", "describe-budgets", "--account-id", account]},
      else: {:error, "accountId: give the twelve digits of an AWS account."}
  end

  # Checked only: `ask/3` asks for the connection's own account, once it has signed in.
  def args("budgets:ViewBudget", params) when params == %{},
    do: {:ok, ["budgets", "describe-budgets"]}

  def args("budgets:ViewBudget", _params),
    do: {:error, "accountId: give the twelve digits of an AWS account."}

  def args("sts:GetCallerIdentity", params) when params == %{},
    do: {:ok, ["sts", "get-caller-identity"]}

  def args("sts:GetCallerIdentity", _params),
    do: {:error, "sts:GetCallerIdentity takes no params."}

  def args(op, _params), do: {:error, "#{inspect(op)} is not one of #{Enum.join(@ops, ", ")}."}

  defp period(params, field, from, to) do
    with %{"start" => start, "end" => finish} = period
         when map_size(period) == 2 and is_binary(start) and is_binary(finish) <- params[field],
         {:ok, s} <- Date.from_iso8601(start),
         {:ok, e} <- Date.from_iso8601(finish),
         :lt <- Date.compare(s, e) do
      {:ok, %{from => Date.to_iso8601(s), to => Date.to_iso8601(e)}}
    else
      _ -> {:error, "#{field}: give {\"start\", \"end\"}, two dates with start before end."}
    end
  end

  defp one_of(params, field, values) do
    if params[field] in values,
      do: {:ok, params[field]},
      else: {:error, "#{field}: give one of #{Enum.join(values, ", ")}."}
  end

  defp metrics(metrics) when is_list(metrics) and metrics != [] and length(metrics) <= 7 do
    if Enum.all?(metrics, &(&1 in @metrics)),
      do: {:ok, Enum.uniq(metrics)},
      else: {:error, "metrics: each is one of #{Enum.join(@metrics, ", ")}."}
  end

  defp metrics(_metrics), do: {:error, "metrics: give a list of #{Enum.join(@metrics, ", ")}."}

  defp group_by(nil), do: {:ok, []}

  defp group_by(groups) when is_list(groups) and length(groups) <= 2 do
    groups
    |> Enum.reduce_while({:ok, []}, fn
      %{"type" => type, "key" => key} = group, {:ok, acc}
      when map_size(group) == 2 and type in @group_types and is_binary(key) and key != "" and
             byte_size(key) <= 1024 ->
        {:cont, {:ok, [%{"Type" => type, "Key" => key} | acc]}}

      _group, _acc ->
        {:halt,
         {:error, "groupBy: each is {\"type\": #{Enum.join(@group_types, "|")}, \"key\"}."}}
    end)
    |> case do
      {:ok, groups} -> {:ok, Enum.reverse(groups)}
      error -> error
    end
  end

  defp group_by(_groups), do: {:error, "groupBy: give at most two groups."}

  defp filter(nil), do: {:ok, []}

  defp filter(filter) when is_map(filter) do
    json = JSON.encode!(filter)

    cond do
      byte_size(json) > @max_filter -> {:error, "filter: it is too long."}
      expression?(filter) -> {:ok, ["--filter", json]}
      true -> {:error, "filter: give a Cost Explorer expression."}
    end
  end

  defp filter(_filter), do: {:error, "filter: give a Cost Explorer expression."}

  defp expression?(%{} = expression) when map_size(expression) == 1 do
    case Enum.at(expression, 0) do
      {key, list} when key in ~w(And Or) and is_list(list) -> Enum.all?(list, &expression?/1)
      {"Not", inner} -> expression?(inner)
      {key, %{}} when key in @expression_keys -> true
      _ -> false
    end
  end

  defp expression?(_expression), do: false

  @doc """
  Runs `requests` (checked with `validate/1` first) for which `allowed?.(connection, op)`
  holds, with `connections` by id, the access `keys` by connection id and `run`
  (`HalC2.Aws.Cli.cli/2` or a fake). Answers
  `%{"answers" => %{key => %{"ok" => answer} | %{"error" => why}},
     "identities" => %{connection => %{"accountId", "arn"} | %{"error" => why}},
     "counts" => %{op => requests}}`.
  Each connection signs in once and says who it is (`sts get-caller-identity`, free) before
  anything is asked in its name; a connection that cannot answers every request of its own
  with why, and costs nothing. `bill.(op)` is asked before each request, every page
  included, and answers `:ok` or why the node's floor refuses it
  (`HalC2.Flows.Meter`); a refused request answers with why, and reaches no one.
  """
  def answer(
        requests,
        connections,
        keys,
        run,
        allowed? \\ fn _, _ -> true end,
        bill \\ fn _ -> :ok end
      )

  def answer(requests, _connections, _keys, _run, _allowed?, _bill)
      when not is_list(requests) or length(requests) > @max_requests,
      do: %{
        "answers" => %{},
        "identities" => %{},
        "counts" => %{},
        "error" => "Give a list of at most #{@max_requests} requests."
      }

  def answer(requests, connections, keys, run, allowed?, bill) do
    {counter, counted} = counter(run)

    {checked, refused} =
      Enum.reduce(requests, {[], %{}}, fn request, {ok, refused} ->
        case validate(request) do
          {:ok, request} ->
            cond do
              not Map.has_key?(connections, request["connection"]) ->
                {ok,
                 Map.put(refused, request["key"], %{
                   "error" => "#{request["connection"]} is not an AWS connection on this MC."
                 })}

              not allowed?.(request["connection"], request["op"]) ->
                {ok,
                 Map.put(refused, request["key"], %{
                   "error" =>
                     "This node may not #{request["op"]} with #{request["connection"]}; grant it first."
                 })}

              true ->
                {[request | ok], refused}
            end

          {:error, why} ->
            key = if is_map(request) and is_binary(request["key"]), do: request["key"], else: "?"
            {ok, Map.put(refused, key, %{"error" => why})}
        end
      end)

    checked = Enum.reverse(checked)

    signed_in =
      checked
      |> Enum.map(& &1["connection"])
      |> Enum.uniq()
      |> Map.new(fn id -> {id, sign_in(connections[id], connections, keys, counter)} end)

    answers =
      checked
      |> Task.async_stream(
        fn request ->
          connection = connections[request["connection"]]

          answer =
            case signed_in[request["connection"]] do
              {:ok, env, identity} ->
                request
                |> own_account(identity)
                |> ask(env, counter, connection, allowed?, bill)

              {:error, why} ->
                %{"error" => why}
            end

          {request["key"], answer}
        end,
        max_concurrency: 4,
        timeout: :infinity,
        ordered: true
      )
      |> Map.new(fn {:ok, pair} -> pair end)

    identities =
      Map.new(signed_in, fn
        {id, {:ok, _env, identity}} -> {id, identity}
        {id, {:error, why}} -> {id, %{"error" => why}}
      end)

    %{
      "answers" => Map.merge(refused, answers),
      "identities" => identities,
      "counts" => counted.()
    }
  end

  defp sign_in(connection, connections, keys, run) do
    with {:ok, env} <- Cli.env(connection, connections, keys, run),
         {:ok, identity} <- run.({"sts:GetCallerIdentity", env}, ["sts", "get-caller-identity"]) do
      {:ok, env, %{"accountId" => identity["Account"], "arn" => identity["Arn"]}}
    else
      {:error, message} -> {:error, Cli.explain(message, connection)}
    end
  end

  defp own_account(%{"op" => "budgets:ViewBudget", "params" => params} = request, identity)
       when params == %{},
       do: %{request | "params" => %{"accountId" => identity["accountId"]}}

  defp own_account(request, _identity), do: request

  # One request's answer. The grant and the floor are asked again before each call, every
  # page included, so a grant revoked while the node runs stops it at its next call, and
  # a page past the floor is never asked.
  defp ask(%{"op" => op, "connection" => id} = request, env, run, connection, allowed?, bill) do
    run = fn env, args ->
      with {:allowed, true} <- {:allowed, allowed?.(id, op)},
           :ok <- bill.(op) do
        run.({op, env}, args)
      else
        {:allowed, false} -> {:error, :revoked}
        {:error, why} -> {:error, {:floor, why}}
      end
    end

    case ask(request, env, run) do
      {:ok, answer} -> %{"ok" => answer}
      {:error, :revoked} -> %{"error" => "This node may no longer #{op} with #{id}."}
      {:error, {:floor, why}} -> %{"error" => why}
      {:error, message} -> %{"error" => Cli.explain(message, connection)}
    end
  end

  defp ask(%{"op" => "sts:GetCallerIdentity"}, env, run),
    do: run.(env, ["sts", "get-caller-identity"])

  defp ask(%{"op" => op, "params" => params}, env, run) do
    {:ok, args} = args(op, params)
    run = fn env, args -> run.(env, args ++ ["--region", Cli.billing_region()]) end

    if op == "ce:GetCostAndUsage",
      do: pages(env, args, run, nil, []),
      else: run.(env, args)
  end

  defp pages(env, args, run, token, read) do
    with {:ok, page} <- run.(env, args ++ if(token, do: ["--next-page-token", token], else: [])) do
      case page["NextPageToken"] do
        next when is_binary(next) and next != "" and length(read) < @max_pages - 1 ->
          pages(env, args, run, next, [page | read])

        _ ->
          {:ok, Enum.reverse([page | read])}
      end
    end
  end

  # `run` wrapped to count each request by operation; the role a connection takes on
  # counts as `sts:AssumeRole`.
  defp counter(run) do
    counts = :counters.new(length(@ops) + 1, [:write_concurrency])
    index = Map.new(Enum.with_index(@ops ++ ["sts:AssumeRole"], 1))

    count = fn
      {op, env}, args ->
        :counters.add(counts, index[op], 1)
        run.(env, args)

      env, ["sts", "assume-role" | _] = args ->
        :counters.add(counts, index["sts:AssumeRole"], 1)
        run.(env, args)

      env, args ->
        run.(env, args)
    end

    counted = fn ->
      for {op, i} <- index, (n = :counters.get(counts, i)) > 0, into: %{}, do: {op, n}
    end

    {count, counted}
  end
end

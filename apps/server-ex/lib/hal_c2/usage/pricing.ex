defmodule HalC2.Usage.Pricing do
  @moduledoc """
  Model rates and cost arithmetic for `HalC2.Usage`.

  Rates come from LiteLLM's `model_prices_and_context_window.json` (the table
  `ccusage` prices against), fetched at most daily and kept in
  `<home>/usage-model-rates.json` so the page still prices offline. A rate is
  `{input, output, cache_read, cache_creation}` in USD per token; a table entry is
  `%{standard: rate, fast: rate | nil, ultrafast: rate | nil}`, the tiers a record's
  speed (`HalC2.Usage.Transcripts`) is priced at. The table URL is
  `config :hal_c2, :usage_rates_url`; a value that is not an http(s) URL is read as a file.
  When it gives no usable table, the same file is asked of GitHub's API: some networks
  block the one host and not the other. `:usage_rates_fallback_url` sets that address; a
  table URL of one's own has no fallback unless it is set. A first host still answering
  after `:usage_rates_head_start_ms` is left to it while the second is asked too, and the
  first usable table is taken.
  """

  @litellm "https://raw.githubusercontent.com/BerriAI/litellm/main/model_prices_and_context_window.json"
  @litellm_api "https://api.github.com/repos/BerriAI/litellm/contents/model_prices_and_context_window.json?ref=main"
  @ttl_ms 24 * 60 * 60 * 1000
  @refresh_floor_ms 60 * 1000
  # Half of what a scan waits for prices (`HalC2.Usage.rates_timeout_ms/0`), so the
  # fallback has the other half.
  @head_start_ms 5_000
  # A read, and a little more than it may take with its connection.
  @read_ms 10_000
  @connect_ms 4_000
  @both_ms @read_ms + @connect_ms + 1_000

  # Locally generated messages, and bare family names that span generations.
  @unpriceable MapSet.new(~w(<synthetic> synthetic opus sonnet haiku fable))

  # Table prefixes of the model makers themselves, whose rate a bare name takes.
  @makers MapSet.new(~w(anthropic deepseek gemini meta mistral openai xai))

  @doc "No rates yet."
  def empty, do: %{table: %{}, fetched_at_ms: nil, failed_at_ms: nil, status: "unavailable"}

  @doc "The contract's `UsagePricing` for `rates`."
  def describe(rates) do
    %{
      "status" => rates.status,
      "source" => url(),
      "fetchedAt" => rates.fetched_at_ms && iso(rates.fetched_at_ms),
      "knownModels" => map_size(rates.table)
    }
  end

  @doc false
  # The last fetched table, kept in the cache.
  def snapshot_path, do: Path.join(HalC2.Paths.cache_dir(), "usage-model-rates.json")

  @doc """
  Loads the table when it is older than the TTL (or than a minute, when `force`d),
  preferring a fresh copy and falling back to the snapshot on disk. With neither,
  every model reports as unpriced. A fetch that failed is not tried again for a minute,
  `force`d or not.
  """
  def load(rates, force) do
    now = System.system_time(:millisecond)
    rates = restore(rates)
    max_age = if force, do: @refresh_floor_ms, else: @ttl_ms

    if within?(rates.fetched_at_ms, now, max_age) or
         within?(rates.failed_at_ms, now, @refresh_floor_ms) do
      rates
    else
      case fetch() do
        {:ok, document, table} ->
          path = snapshot_path()
          snapshot = JSON.encode_to_iodata!(%{"fetchedAtMs" => now, "document" => document})
          _ = File.mkdir_p(Path.dirname(path))
          _ = File.write(path, snapshot)
          %{table: table, fetched_at_ms: now, failed_at_ms: nil, status: "fresh"}

        :error ->
          failed(rates)
      end
    end
  end

  # `rates` with the table saved on disk when none has been loaded.
  defp restore(%{fetched_at_ms: nil} = rates) do
    path = snapshot_path()

    with {:ok, text} <- File.read(path),
         {:ok, %{"fetchedAtMs" => at, "document" => document}} when is_number(at) <-
           JSON.decode(text),
         table when map_size(table) > 0 <- parse(document) do
      %{rates | table: table, fetched_at_ms: at, status: "cached"}
    else
      _ -> rates
    end
  end

  defp restore(rates), do: rates

  @doc "`rates`, or the saved table, after a fetch that failed or was given up on just now."
  def failed(rates) do
    rates = restore(rates)
    # What we serve is now past its TTL and must not claim to be fresh.
    status = if map_size(rates.table) > 0, do: "cached", else: rates.status
    %{rates | failed_at_ms: System.system_time(:millisecond), status: status}
  end

  defp within?(at, now, age), do: at != nil and now - at < age

  @doc false
  def github_api_url, do: @litellm_api

  @doc false
  def head_start_ms, do: @head_start_ms

  defp url, do: Application.get_env(:hal_c2, :usage_rates_url, @litellm)

  defp fallback_url do
    default = if url() == @litellm, do: @litellm_api
    Application.get_env(:hal_c2, :usage_rates_fallback_url, default)
  end

  defp fetch do
    # Tests stand a fetch they control in for the table.
    case Application.get_env(:hal_c2, :usage_rates_fetch) do
      fetch when is_function(fetch, 0) ->
        usable(fetch.())

      nil ->
        case fallback_url() do
          nil -> priced(read(url()))
          fallback -> fetch(url(), fallback)
        end
    end
  end

  # The table is large, so a host that is only slow is not given up on: both are waited
  # for once the first has had its head start. Whoever waits for this bounds it.
  defp fetch(url, fallback) do
    first = Task.async(fn -> read(url) end)
    head_start = Application.get_env(:hal_c2, :usage_rates_head_start_ms, @head_start_ms)

    case Task.yield(first, head_start) do
      {:ok, answer} ->
        with :error <- priced(answer), do: priced(read(fallback))

      nil ->
        second = Task.async(fn -> read(fallback) end)
        first_priced(%{first.ref => first, second.ref => second})
    end
  end

  defp first_priced(tasks) when tasks == %{}, do: :error

  defp first_priced(tasks) do
    receive do
      {ref, answer} when is_map_key(tasks, ref) ->
        Process.demonitor(ref, [:flush])
        others = Map.delete(tasks, ref)

        case priced(answer) do
          :error ->
            first_priced(others)

          found ->
            stop(others)
            found
        end
    after
      @both_ms ->
        stop(tasks)
        :error
    end
  end

  defp stop(tasks) do
    for {_ref, task} <- tasks, do: Task.shutdown(task, :brutal_kill)
  end

  defp priced({:ok, text}), do: usable(JSON.decode(text))
  defp priced(_), do: :error

  # `{:ok, document, table}` when the document read has prices.
  defp usable({:ok, document}) do
    table = parse(document)
    if map_size(table) > 0, do: {:ok, document, table}, else: :error
  end

  defp usable(_), do: :error

  # The text at `url`, not yet decoded: a task hands it over without copying.
  defp read(url) do
    case url do
      "http" <> _ = url ->
        # GitHub's API wants a user agent, and gives a file this size only as `raw`.
        headers = [
          {~c"accept", ~c"application/vnd.github.raw+json, application/json"},
          {~c"user-agent", ~c"hal-c2"}
        ]

        # A redirect would ask yet another host.
        case :httpc.request(
               :get,
               {String.to_charlist(url), headers},
               [
                 timeout: @read_ms,
                 connect_timeout: @connect_ms,
                 autoredirect: false,
                 ssl: :httpc.ssl_verify_host_options(true)
               ],
               body_format: :binary
             ) do
          {:ok, {{_, 200, _}, _, body}} -> {:ok, body}
          other -> {:error, other}
        end

      path ->
        File.read(path)
    end
  rescue
    exception -> {:error, exception}
  end

  @doc """
  Projects a LiteLLM document into `%{normalized_name => entry}`. Entries without both
  an input and an output rate are dropped (half-pricing would under-report). A bare
  name (`gpt-5` for `openai/gpt-5`) is added when no entry has it: at the model maker's
  rate when a maker lists it (a reseller's markup does not count), else at the rate
  every reseller agrees on. Entries of the same kind that disagree leave it unpriced; one
  that leaves out a faster tier does not disagree with one that has it.
  """
  def parse(%{} = document) do
    table =
      for {name, %{"input_cost_per_token" => input, "output_cost_per_token" => output} = entry} <-
            document,
          is_number(input) and is_number(output),
          key = normalize(name),
          key != "",
          into: %{} do
        standard = tier_rate(entry, "")

        # Claude's fast mode bills a multiple of every rate; OpenAI's Fast tier is its
        # priority rates.
        fast =
          case entry["provider_specific_entry"] do
            %{"fast" => multiple} when is_number(multiple) and multiple > 0 ->
              standard |> Tuple.to_list() |> Enum.map(&(&1 * multiple)) |> List.to_tuple()

            _ ->
              tier_rate(entry, "_priority", standard)
          end

        {key,
         %{standard: standard, fast: fast, ultrafast: tier_rate(entry, "_ultrafast", standard)}}
      end

    aliases =
      for {key, entry} <- table,
          alias = bare(key),
          alias != "" and alias != key and not Map.has_key?(table, alias),
          reduce: %{} do
        aliases ->
          rank = if maker?(key), do: :maker, else: :reseller

          Map.update(aliases, alias, %{rank => [entry]}, fn ranks ->
            Map.update(ranks, rank, [entry], &[entry | &1])
          end)
      end

    for {alias, ranks} <- aliases,
        entry = agreed(ranks[:maker] || ranks[:reseller]),
        into: table,
        do: {alias, entry}
  end

  def parse(_), do: %{}

  # The one entry `entries` agree on, each tier from whichever lists it, else nil.
  defp agreed(entries) do
    tiers =
      for tier <- [:standard, :fast, :ultrafast] do
        {tier, entries |> Enum.map(& &1[tier]) |> Enum.reject(&is_nil/1) |> Enum.uniq()}
      end

    if Enum.all?(tiers, fn {_, rates} -> length(rates) < 2 end),
      do: Map.new(tiers, fn {tier, rates} -> {tier, List.first(rates)} end)
  end

  # A tier's rate from the entry's fields ending in `suffix`, nil without both an input
  # and an output rate. A cache rate the tier leaves out keeps the standard tier's ratio
  # to input.
  defp tier_rate(entry, suffix, standard \\ nil) do
    input = entry["input_cost_per_token" <> suffix]
    output = entry["output_cost_per_token" <> suffix]

    if is_number(input) and is_number(output) do
      cache = fn field, at ->
        case {entry[field <> suffix], standard} do
          {rate, _} when is_number(rate) -> rate
          {_, {base, _, _, _}} when base > 0 -> elem(standard, at) / base * input
          _ -> input
        end
      end

      {input, output, cache.("cache_read_input_token_cost", 2),
       cache.("cache_creation_input_token_cost", 3)}
    end
  end

  defp number(value, _default) when is_number(value), do: value
  defp number(_, default), do: default

  @doc "`usagePriceOverrides` from settings, keyed by exact model id."
  def overrides(settings) do
    for {model,
         %{"inputCostPerMillionTokens" => input, "outputCostPerMillionTokens" => output} =
           prices} <- settings["usagePriceOverrides"] || %{},
        is_number(input) and is_number(output),
        into: %{} do
      {String.trim(model),
       {input / 1_000_000, output / 1_000_000,
        number(prices["cacheReadCostPerMillionTokens"], input) / 1_000_000,
        number(prices["cacheWriteCostPerMillionTokens"], input) / 1_000_000}}
    end
  end

  @doc """
  The rate for `model`, if it is priceable. Antigravity names a Gemini model with its
  thinking level (`gemini-4-argon-high`), which costs the same at every level, so a level
  the table does not list itself takes the model's own rate.
  """
  def lookup(table, model) do
    key = model |> normalize() |> String.split("[", parts: 2) |> hd()
    bare = bare(key)

    if bare != "" and not MapSet.member?(@unpriceable, bare),
      do: Map.get(table, key) || Map.get(table, without_level(key, bare))
  end

  defp without_level(key, "gemini-" <> _), do: String.replace(key, ~r/-(low|medium|high)$/, "")
  defp without_level(key, _bare), do: key

  @doc """
  `{cost_usd, cost_source, cache_savings_usd}` for one record at `speed` ("fast" or
  "ultrafast"; anything else is the standard tier, as is a tier the model has no rate
  for). A reported cost wins unless the model has a custom price, which applies as
  entered at every speed; reasoning is inside output, so it is not charged again.
  """
  def price(table, overrides, model, {uncached, cached, creation, output, _}, reported, speed) do
    override = Map.get(overrides, String.trim(model))

    rate =
      case override || lookup(table, model) do
        %{standard: standard, fast: fast, ultrafast: ultrafast} ->
          case speed do
            "fast" -> fast
            "ultrafast" -> ultrafast
            _ -> nil
          end || standard

        rate ->
          rate
      end

    savings =
      case rate do
        {input, _, cache_read, _} -> cached * (input - cache_read)
        nil -> 0
      end

    cond do
      override == nil and is_number(reported) ->
        {reported, "providerReported", savings}

      rate == nil ->
        {0, "unpriced", savings}

      true ->
        {input, out, cache_read, cache_creation} = rate

        {uncached * input + cached * cache_read + creation * cache_creation + output * out,
         "modelPriced", savings}
    end
  end

  defp normalize(model), do: model |> String.trim() |> String.downcase()

  defp maker?(key), do: MapSet.member?(@makers, key |> String.split("/") |> hd())

  defp bare(key), do: key |> String.split("/") |> List.last()

  defp iso(ms), do: ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()
end

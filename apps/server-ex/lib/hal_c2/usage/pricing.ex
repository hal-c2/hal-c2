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
  """

  @litellm "https://raw.githubusercontent.com/BerriAI/litellm/main/model_prices_and_context_window.json"
  @ttl_ms 24 * 60 * 60 * 1000
  @refresh_floor_ms 60 * 1000

  # Locally generated messages, and bare family names that span generations.
  @unpriceable MapSet.new(~w(<synthetic> synthetic opus sonnet haiku fable))

  # Table prefixes of the model makers themselves, whose rate a bare name takes.
  @makers MapSet.new(~w(anthropic deepseek gemini meta mistral openai xai))

  @doc "No rates yet."
  def empty, do: %{table: %{}, fetched_at_ms: nil, status: "unavailable"}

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
  every model reports as unpriced.
  """
  def load(rates, force) do
    now = System.system_time(:millisecond)
    max_age = if force, do: @refresh_floor_ms, else: @ttl_ms
    path = snapshot_path()

    rates =
      with nil <- rates.fetched_at_ms,
           {:ok, text} <- File.read(path),
           {:ok, %{"fetchedAtMs" => at, "document" => document}} when is_number(at) <-
             JSON.decode(text),
           table when map_size(table) > 0 <- parse(document) do
        %{table: table, fetched_at_ms: at, status: "cached"}
      else
        _ -> rates
      end

    if rates.fetched_at_ms != nil and now - rates.fetched_at_ms < max_age do
      rates
    else
      with {:ok, document} <- fetch(),
           table when map_size(table) > 0 <- parse(document) do
        snapshot = JSON.encode_to_iodata!(%{"fetchedAtMs" => now, "document" => document})
        _ = File.mkdir_p(Path.dirname(path))
        _ = File.write(path, snapshot)
        %{table: table, fetched_at_ms: now, status: "fresh"}
      else
        # What we serve is now past its TTL and must not claim to be fresh.
        _ -> if map_size(rates.table) > 0, do: %{rates | status: "cached"}, else: rates
      end
    end
  end

  defp url, do: Application.get_env(:hal_c2, :usage_rates_url, @litellm)

  defp fetch do
    # Tests stand a fetch they control in for the table.
    case Application.get_env(:hal_c2, :usage_rates_fetch) do
      fetch when is_function(fetch, 0) -> fetch.()
      nil -> fetch(url())
    end
  end

  defp fetch(url) do
    case url do
      "http" <> _ = url ->
        case :httpc.request(
               :get,
               {String.to_charlist(url), []},
               [timeout: 10_000, ssl: :httpc.ssl_verify_host_options(true)],
               body_format: :binary
             ) do
          {:ok, {{_, 200, _}, _, body}} -> JSON.decode(body)
          other -> {:error, other}
        end

      path ->
        with {:ok, text} <- File.read(path), do: JSON.decode(text)
    end
  rescue
    exception -> {:error, exception}
  end

  @doc """
  Projects a LiteLLM document into `%{normalized_name => entry}`. Entries without both
  an input and an output rate are dropped (half-pricing would under-report). A bare
  name (`gpt-5` for `openai/gpt-5`) is added when no entry has it: at the model maker's
  rate when a maker lists it (a reseller's markup does not count), else at the rate
  every reseller agrees on. Entries of the same kind that disagree leave it unpriced.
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
      for {key, rate} <- table,
          alias = bare(key),
          alias != "" and alias != key and not Map.has_key?(table, alias),
          reduce: %{} do
        aliases ->
          rank = if maker?(key), do: :maker, else: :reseller

          Map.update(aliases, alias, %{rank => MapSet.new([rate])}, fn ranks ->
            Map.update(ranks, rank, MapSet.new([rate]), &MapSet.put(&1, rate))
          end)
      end

    for {alias, ranks} <- aliases,
        [rate] <- [MapSet.to_list(ranks[:maker] || ranks[:reseller])],
        into: table,
        do: {alias, rate}
  end

  def parse(_), do: %{}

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

  @doc "The rate for `model`, if it is priceable."
  def lookup(table, model) do
    key = model |> normalize() |> String.split("[", parts: 2) |> hd()
    bare = bare(key)
    if bare != "" and not MapSet.member?(@unpriceable, bare), do: Map.get(table, key)
  end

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

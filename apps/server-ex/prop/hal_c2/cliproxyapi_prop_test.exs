Code.require_file("../../../../plugins/cliproxyapi/mc/usage.ex", __DIR__)
Code.require_file("../../../../plugins/cliproxyapi/mc/proxy.ex", __DIR__)
Code.require_file("../../../../plugins/cliproxyapi/mc/hubs.ex", __DIR__)
Code.require_file("../../../../plugins/cliproxyapi/mc/usage_limits.ex", __DIR__)
Code.require_file("../../../../plugins/cliproxyapi/mc/instances.ex", __DIR__)
Code.require_file("../../../../plugins/cliproxyapi/mc/requests.ex", __DIR__)
Code.require_file("../../../../plugins/cliproxyapi/mc/oauth.ex", __DIR__)
Code.require_file("../../../../plugins/cliproxyapi/mc/models.ex", __DIR__)

defmodule HalC2.CliProxyApiPropTest do
  @moduledoc """
  The CLIProxyAPI plugin's stateful parts, in `plugins/cliproxyapi/mc`.

  Usage (`HalC2Plugins.CliProxyApi.Usage`): batches of usage records, well formed or
  not, added as the days pass. After every step it holds, for each UTC hour × account
  × model of the last 30 days, the sums of the records that fall there and nothing
  else; so it never holds more entries than hours × accounts × models, its page rows
  are those sums per day newest day first, what it hands HAL-C2's Usage
  (`records/2`) is one per hour, account and model, names each account as the labels
  do and adds up per account to every request it kept, and what it writes to disk
  reads back as it was. The labels (`labels/3`) name each listed account by its email
  or name, two of one email apart by provider, and keep a name only while its account
  is listed or has usage.

  The supervisor (`HalC2Plugins.CliProxyApi.Proxy`) as a state machine over the fake
  binary (`test/support/fake_cli_proxy_api.sh`): runs with one config or another, the
  same one again, halts, the proxy failing (and failing again while it waits to
  restart, as `run/1` and `halt/0` come in, or with its binary gone so the restart
  cannot start, or with its port taken by another program so the restart fails to
  bind), and the MC dying with the proxy still up. After every step at most one of the
  processes it ever started still runs, the one its status and pidfile name; a failed
  proxy, or a restart that could not start, is started again after a backoff that
  doubles to its cap and starts over with a new config; one whose port is taken is
  `failed` with no restart waiting, until the next run; a halted one stays down; and
  the proxy a dead MC left behind is stopped by the next run. Every wait is on a
  message the supervisor sends, never a sleep.

  The plugin process is modelled only for the port it runs the proxy on
  (`cliproxyapi_port_prop_test.exs`) and the release it runs
  (`cliproxyapi_release_prop_test.exs`). The rest of what it decides is what the proxy's
  management API, the MC's settings and the host answer it, so a model of it would be
  a model of the fake proxy; `features/plugins/cliproxyapi.feature` drives it through
  each of those answers instead. Pure properties below also cover takeover restoration,
  device sign-in transitions, the recent-request sanitization boundary, the hub ledger
  (its keys, its secret references, changes that could not be saved or were cut short)
  with what Limits reads from it beside the plugin's own proxy, and what a
  picker lists of the models the proxy serves (`HalC2Plugins.CliProxyApi.Models`), and
  when a pool whose limit stopped a turn is back (`UsageLimits.pool_reset/3`).
  """
  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  @moduletag timeout: :infinity

  alias HalC2Plugins.CliProxyApi.{Hubs, Instances, Models, OAuth, Proxy, Requests, Usage}
  alias HalC2Plugins.CliProxyApi.UsageLimits

  @today ~D[2026-11-19]
  @accounts ["a1", "a2", "k1", "unknown"]
  @models ["m1", "m2", "m3", "unknown"]
  @backoff {10, 80}
  @binary Path.expand("../../test/support/fake_cli_proxy_api.sh", __DIR__)
  @wait_ms 10_000
  # The port the config names: the fake listens on nothing, so any port does.
  @port 18_317

  # -- Pool resets ---------------------------------------------------------------

  @now ~U[2026-12-27 12:00:00Z]

  # A pool is back at the first hour at which some account has none of the windows it
  # spent, whichever order they come in; and no hour is named for a pool that had an
  # account to spare, or one with a spent window whose end is not known.
  property "a pool is back the first hour one of its accounts is, and only a spent one is",
    numtests: HalC2.Prop.numtests(300) do
    forall pool <- resize(5, list(resize(4, list(window())))) do
      accounts =
        for windows <- pool do
          %{
            "usageLimits" => %{
              "windows" =>
                for {{spent?, hours}, n} <- Enum.with_index(windows) do
                  %{
                    "id" => "w#{n}",
                    "usedPercent" => if(spent?, do: 100, else: 99),
                    "resetsAt" => hours && hour(hours)
                  }
                end
            }
          }
        end

      spent = for windows <- pool, do: for({true, hours} <- windows, do: hours)

      expected =
        if pool != [] and Enum.all?(spent, &(&1 != [] and nil not in &1)),
          do:
            Enum.find(1..9, fn at -> Enum.any?(spent, fn w -> Enum.all?(w, &(&1 <= at)) end) end)

      reset = UsageLimits.pool_reset(accounts, "gpt-5.4", @now)

      (reset == (expected && hour(expected)))
      |> when_fail(IO.puts("Pool: #{inspect(pool)}\nReset: #{inspect(reset)}"))
    end
  end

  # Mostly spent with a known end: only a pool of several such accounts has an hour to name.
  defp window,
    do: {weighted_union([{6, true}, {1, false}]), weighted_union([{1, nil}, {12, integer(1, 9)}])}

  defp hour(hours), do: @now |> DateTime.add(hours, :hour) |> DateTime.to_iso8601()

  # -- Models --------------------------------------------------------------------

  # Whatever a proxy serves, in any order: a picker lists its own provider's models and
  # each name once; an alias runs the highest version its family is served plain in, a
  # variant never; and a model is legacy exactly when it is older than that.
  property "an instance lists its provider's models, and an alias runs the newest served",
    numtests: HalC2.Prop.numtests(300) do
    forall models <- list(served_model()) do
      ids = Enum.map(models, &model_id/1)
      %{"models" => rows, "env" => env} = Models.served("claude", ids)
      %{"models" => codex, "env" => codex_env} = Models.served("codex", ids)

      newest =
        for {:claude, family, version, "", _spelling} <- models, reduce: %{} do
          acc -> Map.update(acc, family, version, &max(&1, version))
        end

      by_id = Map.new(models, &{model_id(&1), &1})
      slugs = Enum.map(rows, & &1["slug"])
      names = Enum.map(rows, & &1["name"])

      aliases =
        for family <- ["opus", "sonnet", "haiku"], into: %{} do
          id = env["ANTHROPIC_DEFAULT_#{String.upcase(family)}_MODEL"]
          {family, id && by_id[id]}
        end

      (Enum.all?(slugs, &match?({:claude, _, _, _, _}, by_id[&1])) and
         Enum.all?(codex, &match?({:gpt, _, _}, by_id[&1["slug"]])) and
         codex_env == %{} and
         names == Enum.uniq(names) and
         length(rows) ==
           models
           |> Enum.filter(&(elem(&1, 0) == :claude))
           |> Enum.uniq_by(&Tuple.delete_at(&1, 4))
           |> length() and
         Enum.all?(rows, fn row ->
           {:claude, family, version, _variant, _spelling} = by_id[row["slug"]]
           row["isLegacy"] == version < Map.get(newest, family, {0, 0})
         end) and
         Enum.all?(aliases, fn
           {family, nil} ->
             not is_map_key(newest, family)

           {family, {:claude, of, version, variant, _}} ->
             of == family and variant == "" and version == newest[family]
         end) and
         Models.served("claude", Enum.reverse(ids)) == Models.served("claude", ids))
      |> when_fail(
        IO.puts("Served: #{inspect(ids)}\nRows: #{inspect(rows)}\nEnv: #{inspect(env)}")
      )
    end
  end

  defp served_model do
    version = {integer(4, 6), integer(0, 11)}

    frequency([
      {5,
       {:claude, elements(["opus", "sonnet", "haiku"]), version,
        elements(["", "", "high", "low"]), elements([:dashed, :dotted])}},
      {1, {:gpt, version, elements(["", "-astra"])}},
      {1, {:other, elements(["gemini-3.1-pro", "grok-5", "gpt-image-2", "codex-auto-review"])}}
    ])
  end

  defp model_id({:claude, family, {major, minor}, variant, spelling}) do
    separator = if spelling == :dashed, do: "-", else: "."
    suffix = if variant == "", do: "", else: "-" <> variant
    "claude-#{family}-#{major}#{separator}#{minor}#{suffix}"
  end

  defp model_id({:gpt, {major, minor}, variant}), do: "gpt-#{major}.#{minor}#{variant}"
  defp model_id({:other, id}), do: id

  # -- Usage ---------------------------------------------------------------------

  property "usage is the sums of the last 30 days per hour, account and model",
    numtests: HalC2.Prop.numtests(300) do
    forall steps <- list(oneof([{:add, list(record())}, {:tick, integer(0, 12)}])) do
      {_today, usage, kept} =
        Enum.reduce(steps, {@today, Usage.new(), []}, fn
          {:add, records}, {today, usage, kept} ->
            {today, Usage.add(usage, records, today), window(kept ++ accepted(records), today)}

          {:tick, days}, {today, usage, kept} ->
            today = Date.add(today, days)
            {today, Usage.prune(usage, today), window(kept, today)}
        end)

      expected = sums(kept)
      today = Enum.reduce(steps, @today, &tick/2)
      rows = Usage.rows(usage, today, Usage.days())
      labels = %{"a1" => "one@example.com", "k1" => "keys"}
      records = Usage.records(usage, labels)
      days = usage |> Map.keys() |> Enum.uniq_by(fn {hour, a, m} -> {day(hour), a, m} end)
      output = kept |> Enum.map(fn {_, totals} -> totals["outputTokens"] end) |> Enum.sum()

      per_account = fn pairs ->
        pairs
        |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
        |> Map.new(fn {account, requests} -> {account, Enum.sum(requests)} end)
      end

      kept_per_account =
        per_account.(for {{_, a, _}, t} <- kept, do: {Map.get(labels, a, a), t["requests"]})

      records_per_account = per_account.(for r <- records, do: {r["account"], r["requests"]})

      (usage == expected and
         map_size(usage) <= Usage.days() * 24 * length(@accounts) * length(@models) and
         Usage.load(Usage.dump(usage)) == usage and
         length(rows) == length(days) and
         Enum.map(rows, & &1["day"]) == Enum.sort(Enum.map(rows, & &1["day"]), :desc) and
         Enum.sum(Enum.map(rows, & &1["requests"])) == length(kept) and
         length(records) == map_size(usage) and
         records_per_account == kept_per_account and
         Enum.sum(Enum.map(records, & &1["requests"])) == length(kept) and
         Enum.sum(Enum.map(records, & &1["outputTokens"])) == output and
         Enum.all?(records, &(&1["inputTokens"] >= 0 and &1["costUsd"] == nil)))
      |> when_fail(
        IO.puts(
          "Usage: #{inspect(usage, pretty: true)}\nExpected: #{inspect(expected, pretty: true)}"
        )
      )
      |> aggregate(Enum.map(steps, &elem(&1, 0)))
    end
  end

  property "accounts are named by their email, one email's apart by provider",
    numtests: HalC2.Prop.numtests(300) do
    forall {lists, usage_ids} <-
             {list(list(credential())), list(elements(["c1", "c2", "c3", "c4", "k1"]))} do
      usage = Map.new(usage_ids, &{{"2026-11-19T10", &1, "m1"}, %{}})

      {labels, ok} =
        Enum.reduce(lists, {%{}, true}, fn accounts, {known, ok} ->
          labels = Usage.labels(accounts, known, usage)
          listed = for %{"id" => id} = a <- accounts, name(a) != nil, into: %{}, do: {id, a}

          by_label = labels |> Map.take(Map.keys(listed)) |> Enum.group_by(&elem(&1, 1))

          named =
            Enum.all?(listed, fn {id, account} ->
              String.starts_with?(labels[id], name(account))
            end)

          # Two listed accounts share a name only when nothing tells them apart: one email
          # and one provider, or one email and no provider.
          apart =
            Enum.all?(by_label, fn {_, ids} ->
              ids
              |> Enum.uniq_by(fn {id, _} -> {name(listed[id]), listed[id]["provider"]} end)
              |> length() == 1
            end)

          live =
            Enum.all?(Map.keys(labels), fn id ->
              Map.has_key?(listed, id) or Enum.any?(usage_ids, &(&1 == id))
            end)

          kept =
            Enum.all?(known, fn {id, label} ->
              Map.has_key?(listed, id) or id not in usage_ids or labels[id] == label
            end)

          stable = Usage.labels(accounts, labels, usage) == labels
          {labels, ok and named and apart and live and kept and stable}
        end)

      (ok and Usage.load_labels(JSON.decode!(JSON.encode!(labels))) == labels)
      |> when_fail(IO.puts("Lists: #{inspect(lists, pretty: true)}"))
    end
  end

  # A credential as the proxy lists it: by id, with an email, a name, both or neither.
  defp credential do
    let {id, email, name, provider} <-
          {elements(["c1", "c2", "c3", "c4"]), elements([nil, "", "a@x", "b@x"]),
           elements([nil, "file.json"]), elements([nil, "claude", "codex"])} do
      %{"id" => id, "email" => email, "name" => name, "provider" => provider}
    end
  end

  defp name(account),
    do: Enum.find([account["email"], account["name"]], &(is_binary(&1) and &1 != ""))

  defp tick({:tick, days}, today), do: Date.add(today, days)
  defp tick(_step, today), do: today

  # A record a day of up to 40 days back, its account and model named or not, its
  # tokens counted or not; now and then one the queue should never hold.
  defp record do
    frequency([
      {8,
       let {back, hour, auth, source, nick, model, failed, tokens} <-
             {integer(0, 40), integer(0, 23), elements([nil, "", "a1", "a2"]),
              elements([nil, "k1"]), elements([nil, "", "m1"]), elements([nil, "m2", "m3"]),
              boolean(), tokens()} do
         at = DateTime.new!(Date.add(@today, -back), Time.new!(hour, 0, 0))

         %{
           "timestamp" => DateTime.to_iso8601(at),
           "auth_id" => auth,
           "source" => source,
           "alias" => nick,
           "model" => model,
           "failed" => failed,
           "tokens" => tokens
         }
       end},
      {1, elements(["not a record", %{"timestamp" => "yesterday"}, %{"model" => "m1"}, 7])}
    ])
  end

  defp tokens do
    oneof([
      nil,
      let {input, output, total, cached} <-
            {integer(0, 500), integer(0, 500), elements([0, nil, 1_000, -4]),
             elements([nil, 3, "x"])} do
        %{
          "input_tokens" => input,
          "output_tokens" => output,
          "total_tokens" => total,
          "cached_tokens" => cached
        }
      end
    ])
  end

  # The model: the records kept, as {key, totals}, and their sums.
  defp accepted(records) do
    for %{"timestamp" => at} = record <- records,
        is_binary(at),
        {:ok, time, _} <- [DateTime.from_iso8601(at)] do
      account = named(record["auth_id"]) || named(record["source"]) || "unknown"
      model = named(record["alias"]) || named(record["model"]) || "unknown"
      tokens = record["tokens"] || %{}
      input = tokens["input_tokens"] || 0
      output = tokens["output_tokens"] || 0
      total = tokens["total_tokens"]

      {{String.slice(DateTime.to_iso8601(time), 0, 13), account, model},
       %{
         "requests" => 1,
         "failed" => if(record["failed"], do: 1, else: 0),
         "inputTokens" => input,
         "outputTokens" => output,
         "cachedTokens" =>
           if(is_integer(tokens["cached_tokens"]), do: tokens["cached_tokens"], else: 0),
         "reasoningTokens" => 0,
         "totalTokens" => if(is_integer(total) and total > 0, do: total, else: input + output),
         "latencyMs" => 0,
         "latencySamples" => 0,
         "estimatedCostUsd" => 0,
         "costedRequests" => 0
       }}
    end
  end

  defp day(hour), do: String.slice(hour, 0, 10)

  defp named(""), do: nil
  defp named(name), do: name

  defp window(kept, today) do
    oldest = today |> Date.add(1 - Usage.days()) |> Date.to_iso8601()
    Enum.filter(kept, fn {{hour, _, _}, _} -> hour >= oldest end)
  end

  defp sums(kept) do
    Enum.reduce(kept, %{}, fn {key, totals}, sums ->
      Map.update(sums, key, totals, &Map.merge(&1, totals, fn _field, a, b -> a + b end))
    end)
  end

  # -- Takeover, OAuth and recent requests ------------------------------------------

  property "takeover suspension always restores standalone instead of dismissing it",
    numtests: HalC2.Prop.numtests(200) do
    forall rounds <- resize(8, list({integer(1, 4), boolean()})) do
      {_entry, ok} =
        Enum.reduce(rounds, {nil, true}, fn {port, released}, {entry, ok} ->
          base = "http://127.0.0.1:#{18_400 + port}"
          desired = Instances.desired("claude", base, "client-key", "/plugin/claude")
          decision = Instances.decide(entry, nil, desired, released)
          dismissed = Instances.decide(%{"state" => "dismissed"}, nil, desired, released)

          suspended = %{
            "state" => "suspended",
            "digest" => Instances.digest(desired)
          }

          {suspended, ok and match?({:put, ^desired}, decision) and dismissed == :keep}
        end)

      ok
    end
  end

  property "device sign-in moves only through waiting, error and completion",
    numtests: HalC2.Prop.numtests(200) do
    forall events <-
             resize(10, list(elements([:pending, :complete, :error, :cancel, :restart]))) do
      {_session, ok} =
        Enum.reduce(events, {nil, true}, fn event, {session, ok} ->
          {next, step_ok} = sign_in_step(session, event)
          {next, ok and step_ok}
        end)

      ok
    end
  end

  defp sign_in_step(_session, :restart), do: {device_session(), true}
  defp sign_in_step(nil, _event), do: {nil, true}

  defp sign_in_step(%{"status" => "wait"} = session, :pending) do
    assert_oauth(OAuth.update(session, %{"status" => "pending"}), session, :waiting)
  end

  defp sign_in_step(%{"status" => "wait"} = session, :complete) do
    {next, ok} = assert_oauth(OAuth.update(session, %{"status" => "ok"}), nil, :complete)
    {next, ok}
  end

  defp sign_in_step(%{"status" => "wait"} = session, :error) do
    {:error, next} = OAuth.update(session, %{"status" => "error", "error" => "denied"})

    {next,
     next["status"] == "error" and next["error"] == "denied" and
       next["flow"] == "device" and next["userCode"] == "ABCD-1234"}
  end

  defp sign_in_step(_session, :cancel), do: {nil, true}

  # Terminal sessions are no longer polled by the plugin.
  defp sign_in_step(session, _event), do: {session, true}

  defp assert_oauth({expected, next}, next, expected),
    do: {next, next == nil or next["flow"] == "device"}

  defp device_session do
    {:ok, session} =
      OAuth.start("kimi", %{
        "flow" => "device",
        "user_code" => "ABCD-1234",
        "expires_in" => 900,
        "url" => "https://example.invalid/device",
        "state" => "state-1"
      })

    session
  end

  property "recent requests stay bounded, consistent and free of diagnostics",
    numtests: HalC2.Prop.numtests(200) do
    forall batches <- resize(6, list(resize(4, list(observation_input())))) do
      Enum.reduce(batches, [], fn batch, items ->
        items = Requests.add(items, batch)
        summary = Requests.summary(items)
        encoded = JSON.encode!(%{"items" => items, "summary" => summary})

        true = length(items) <= Requests.limit()
        true = summary["requests"] == length(items)
        true = summary["failed"] == Enum.count(items, & &1["failed"])

        true =
          if items == [],
            do: summary["successRate"] == nil,
            else:
              is_number(summary["successRate"]) and summary["successRate"] >= 0 and
                summary["successRate"] <= 100

        true = summary["tokens"] >= 0 and summary["inputTokens"] >= 0
        true = summary["avgLatencyMs"] >= 0 and summary["p95LatencyMs"] >= 0
        true = not String.contains?(encoded, "sk-live-secret")
        true = not String.contains?(encoded, "response_headers")
        true = not String.contains?(encoded, ~s("api_key":))
        true = not String.contains?(encoded, ~s("body":))
        items
      end)

      true
    end
  end

  defp observation_input do
    frequency([
      {8,
       let {failed, input, output, latency} <-
             {boolean(), integer(0, 500), integer(0, 500), integer(0, 2_000)} do
         %{
           "request_id" => "request",
           "failed" => failed,
           "latency_ms" => latency,
           "api_key" => "sk-live-secret",
           "response_headers" => %{"authorization" => "Bearer sk-live-secret"},
           "fail" => %{
             "code" => "upstream_error",
             "message" => "Bearer sk-live-secret",
             "body" => %{"api_key" => "sk-live-secret"}
           },
           "tokens" => %{"input_tokens" => input, "output_tokens" => output}
         }
       end},
      {1, elements([nil, "bad", 7, %{}])}
    ])
  end

  # -- Hubs ----------------------------------------------------------------------

  # Each address and the place it names: the ledger holds one hub for each place.
  @place_of %{
    "https://a.example" => :a,
    "http://A.example/" => :a,
    "https://a.example/one" => :a_one,
    "https://A.example/one/" => :a_one,
    "https://a.example/two" => :a_two,
    "https://b.example:8318" => :b,
    "http://127.0.0.1:8317" => :local,
    "https://a.example/management.html" => :a,
    "https://a.example/one/management.html#/login" => :a_one
  }
  @hub_keys ["key-1-secret", "key-2-secret"]
  @hub_references for name <- ["one", "two"],
                      do: %{"provider" => "work", "reference" => "op://vault/#{name}/key"}
  # Which proxy each address reaches, written out rather than computed.
  @proxy_of %{
    "https://a.example" => :a,
    "http://A.example/" => :a_plain,
    "https://a.example/one" => :a_one,
    "https://A.example/one/" => :a_one,
    "https://a.example/two" => :a_two,
    "https://b.example:8318" => :b,
    "http://127.0.0.1:8317" => :local,
    "http://localhost:8317/" => :local,
    "http://[::1]:8317" => :local,
    "https://c.example" => :c,
    "https://a.example/management.html" => :a,
    "https://a.example/one/management.html#/login" => :a_one,
    "https://a.example/one/management.html/" => :a_one
  }

  @work %{
    "kind" => "one_password",
    "label" => "Work",
    "config" => %{"account" => "team.1password.com"}
  }

  property "the hub ledger is what was added, a key goes with the address it was saved with, and Limits reads each proxy once",
    numtests: HalC2.Prop.numtests(200) do
    forall ops <- list(hub_op()) do
      HalC2.Prop.explain(
        fn ->
          dir = Path.join(HalC2.Prop.scratch_home("cliproxyapi-hubs"), "plugin")
          File.mkdir_p!(dir)
          HalC2.Prop.start_services([HalC2.Settings])
          HalC2.Settings.update(&Map.put(&1, "secretProviders", %{"work" => @work}))
          start = hub_step(dir, {:permit, true}, %{hubs: [], permitted: true, was: [], left: %{}})

          held =
            Enum.reduce_while(ops, true, fn op, _ ->
              model = hub_step(dir, op, Process.get(:hub_model, start))
              Process.put(:hub_model, model)
              if hubs_match?(dir, model), do: {:cont, true}, else: {:halt, {:failed, op}}
            end)

          Process.delete(:hub_model)
          HalC2.Prop.stop_services()

          (held == true)
          |> when_fail(IO.puts("Ops: #{inspect(ops)}\nHeld: #{inspect(held)}"))
          |> aggregate(Enum.map(ops, &elem(&1, 0)))
        end,
        fn -> %{ops: ops} end
      )
    end
  end

  # `:unsaved` is a change whose ledger cannot be saved, `:cut_short` what a crash before
  # the ledger was saved, or before the old key was forgotten, leaves behind, `:overtaken`
  # a hub added by reference while the reference's provider is being removed, `:start` the
  # plugin starting, and `:permit` the user granting or withdrawing its permission.
  defp hub_op do
    frequency([
      {4, hub_change()},
      {1, {:unsaved, hub_change()}},
      {1, {:drop_key, hub_url()}},
      {1, {:cut_short, oneof(@hub_references)}},
      {1, {:overtaken, hub_url(), oneof(@hub_references)}},
      {1, {:start, nil}},
      {1, {:permit, boolean()}}
    ])
  end

  defp hub_change do
    frequency([
      {4,
       {:add, hub_url(), oneof(@hub_keys ++ @hub_references), oneof([nil, "Team hub", "  Ops  "])}},
      {2, {:remove, hub_url()}},
      {1, {:toggle, hub_url(), boolean()}}
    ])
  end

  defp hub_url, do: oneof(Map.keys(@place_of))

  # The model's `hubs`: [{id, hub, key}] in the order `Hubs.list/1` answers, `key` nil once
  # its file is gone. Adding a hub at a place already there updates it under its id and
  # moves it last, switched on; any other gets an id no hub has. `was` is every hub ever
  # held with the key it was saved with: what a reading that began then goes on with.
  # `left` are the references no hub names that are still kept, by name.
  defp hub_step(dir, {:add, _url, key, _label} = op, %{permitted: false} = model)
       when is_map(key) do
    {:error, _} = hub_change(dir, op, model.hubs)
    model
  end

  defp hub_step(dir, op, model) when elem(op, 0) in [:add, :remove, :toggle],
    do: changed(dir, op, model)

  defp hub_step(dir, {:unsaved, change}, model) do
    # A folder where the ledger is written before it is moved into place.
    blocker = Path.join(dir, "hubs.json.tmp")
    File.rm_rf!(blocker)
    File.mkdir_p!(Path.join(blocker, "full"))
    {:error, _} = hub_change(dir, change, model.hubs)
    File.rm_rf!(blocker)
    forgotten(model)
  end

  defp hub_step(dir, {:drop_key, url}, model) do
    case hub_at(model.hubs, url) do
      {id, %{"keyFile" => name}, _} ->
        File.rm(hub_key_path(dir, name))

        hubs =
          for {hub_id, hub, key} <- model.hubs,
              do: {hub_id, hub, if(hub_id == id, do: nil, else: key)}

        %{model | hubs: hubs}

      _ ->
        model
    end
  end

  defp hub_step(dir, {:cut_short, reference}, model) do
    name = "left-#{System.unique_integer([:positive])}"
    File.mkdir_p!(Path.join(dir, "hub-keys"))
    File.write!(hub_key_path(dir, name), "left-behind")
    put_reference(name, reference)
    put_in(model.left[name], reference)
  end

  # The provider is gone from what a write starts from, not yet from what a read answers.
  # Once it is removed, no reference to it is left for the one set up after it.
  defp hub_step(dir, {:overtaken, url, reference}, model) do
    path = Path.join(HalC2.Paths.config_dir(), "settings.json")
    held = path |> File.read!() |> JSON.decode!()
    File.write!(path, JSON.encode!(Map.put(held, "secretProviders", %{})))
    {:error, _} = hub_change(dir, {:add, url, reference, nil}, model.hubs)

    {:ok, _} = HalC2.Settings.update(& &1)
    {:ok, _} = HalC2.Settings.update(&Map.put(&1, "secretProviders", %{"work" => @work}))

    hubs =
      for {id, hub, key} <- model.hubs,
          do: {id, hub, if(is_map_key(hub, "secret"), do: nil, else: key)}

    %{model | hubs: hubs, left: %{}}
  end

  defp hub_step(dir, {:start, nil}, model) do
    :ok = Hubs.forget_unnamed(dir)
    forgotten(model)
  end

  defp hub_step(_dir, {:permit, permitted}, model) do
    granted = if permitted, do: ["providers:configure"], else: []
    put_plugin(&Map.put(&1, "granted", granted))
    %{model | permitted: permitted}
  end

  defp changed(dir, op, model) do
    {:ok, hubs} = hub_change(dir, op, model.hubs)
    was = for {_, hub, key} <- hubs, do: {hub, key}
    kept = for {_, %{"secret" => name}, _} <- hubs, do: name

    left =
      for {_, %{"secret" => name}, key} <- model.hubs,
          name not in kept and key != nil,
          into: model.left,
          do: {name, key}

    forgotten(%{model | hubs: hubs, was: Enum.uniq(was ++ model.was), left: left})
  end

  # Without its permission the plugin cannot drop a reference yet.
  defp forgotten(%{permitted: true} = model), do: %{model | left: %{}}
  defp forgotten(model), do: model

  # Makes one change through `Hubs`: `{:ok, hubs}` as the model's hubs are then, or the
  # error it answered.
  defp hub_change(dir, {:add, url, key, label}, hubs) do
    input = %{"url" => url, "key" => key}
    input = if label, do: Map.put(input, "label", label), else: input

    with {:ok, hub} <- Hubs.add(dir, input) do
      ids = for {id, _, _} <- hubs, do: id

      true =
        case hub_at(hubs, url) do
          nil -> hub["id"] not in ids
          {id, _, _} -> hub["id"] == id
        end

      true = hub["url"] == url
      {:ok, Enum.reject(hubs, fn {id, _, _} -> id == hub["id"] end) ++ [{hub["id"], hub, key}]}
    end
  end

  defp hub_change(dir, {:remove, url}, hubs) do
    id = hub_id(hubs, url)
    with :ok <- Hubs.remove(dir, id), do: {:ok, Enum.reject(hubs, &(elem(&1, 0) == id))}
  end

  defp hub_change(dir, {:toggle, url, enabled}, hubs) do
    id = hub_id(hubs, url)

    with :ok <- Hubs.set_enabled(dir, id, enabled) do
      {:ok,
       Enum.map(hubs, fn
         {^id, hub, key} -> {id, Map.put(hub, "enabled", enabled), key}
         other -> other
       end)}
    end
  end

  defp hub_id(hubs, url) do
    case hub_at(hubs, url) do
      {id, _, _} -> id
      nil -> "cliproxy-gone"
    end
  end

  # The hub at the place `url` names, or nil.
  defp hub_at(hubs, url),
    do: Enum.find(hubs, fn {_, hub, _} -> @place_of[hub["url"]] == @place_of[url] end)

  defp hub_key_path(dir, name),
    do: Path.join([dir, "hub-keys", Base.url_encode64(name, padding: false) <> ".key"])

  defp put_plugin(fun) do
    HalC2.Settings.update(fn settings ->
      Map.update(settings, "plugins", %{"cliproxyapi" => fun.(%{})}, fn plugins ->
        Map.put(plugins, "cliproxyapi", fun.(plugins["cliproxyapi"] || %{}))
      end)
    end)
  end

  defp put_reference(name, reference) do
    put_plugin(fn config ->
      Map.update(config, "secretReferences", %{name => reference}, &Map.put(&1, name, reference))
    end)
  end

  defp hubs_match?(dir, model) do
    expected = Enum.map(model.hubs, fn {_, hub, _} -> hub end)
    enabled = Enum.reject(expected, &(&1["enabled"] == false))
    settings = HalC2.Settings.settings()
    references = get_in(settings, ["plugins", "cliproxyapi", "secretReferences"]) || %{}

    named =
      for {_, %{"secret" => name}, key} when key != nil <- model.hubs, into: %{}, do: {name, key}

    keys_kept_out =
      case File.read(Path.join(dir, "hubs.json")) do
        {:ok, text} ->
          Enum.all?(@hub_keys, &(not String.contains?(text <> inspect(settings), &1)))

        _ ->
          model.hubs == []
      end

    Hubs.list(dir) == expected and Hubs.enabled(dir) == enabled and keys_kept_out and
      references == Map.merge(named, model.left) and
      Enum.all?(model.hubs, fn {_, hub, key} -> asked_with(dir, hub, references) == key end) and
      Enum.all?(model.was, fn {hub, key} -> asked_with(dir, hub, references) in [nil, key] end) and
      Enum.all?(owns(), &(UsageLimits.targets(dir, &1) == expected_targets(enabled, &1)))
  end

  # The key `hub` is asked with, or the reference it is read from, or nil for none.
  defp asked_with(_dir, %{"secret" => name}, references), do: references[name]

  defp asked_with(dir, hub, _references) do
    case Hubs.read_key(dir, hub) do
      {:ok, key} -> key
      {:error, _} -> nil
    end
  end

  # The plugin's own proxy as the plugin's server hands it to Limits: on its way,
  # answering, or failed, at each address.
  defp owns do
    [nil] ++
      for url <- Map.keys(@proxy_of),
          own <- [%{"url" => url, "key" => "mgmt"}, %{"url" => url, "error" => "down"}],
          do: own
  end

  # An answering proxy is read first and stands for the hubs at its address; a failed
  # one is listed with its error unless a hub at its address stands for it.
  defp expected_targets(enabled, own) do
    hubs = Enum.map(enabled, &{:hub, &1})
    at_own = fn {:hub, hub} -> own && @proxy_of[hub["url"]] == @proxy_of[own["url"]] end

    case own do
      nil -> hubs
      %{"key" => _} -> [{:own, own} | Enum.reject(hubs, at_own)]
      %{"error" => _} -> if Enum.any?(hubs, at_own), do: hubs, else: [{:own, own} | hubs]
    end
  end

  # -- The supervisor ------------------------------------------------------------

  property "the proxy runs once, restarts after its backoff and stops when told",
    numtests: HalC2.Prop.numtests(40) do
    trap_exit do
      forall cmds <- commands(__MODULE__) do
        HalC2.Prop.explain(
          fn ->
            home = HalC2.Prop.scratch_home("cliproxyapi")
            HalC2.Prop.put_env(:cliproxyapi, backoff_ms: @backoff)
            Process.put(:home, home)
            Process.put(:pids, [])
            put_binary()
            put_config(home)
            start_proxy()

            {history, state, result} =
              try do
                run_commands(__MODULE__, cmds)
              after
                cleanup()
                HalC2.Prop.stop_services()
              end

            (result == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  def initial_state,
    do: %{spec: nil, up: false, restarts: 0, backoff: elem(@backoff, 0), orphan: false}

  def command(%{up: true} = s) do
    frequency([
      {3, {:call, __MODULE__, :run, [config()]}},
      {2, {:call, __MODULE__, :halt, []}},
      {3, {:call, __MODULE__, :fail, []}},
      {2, {:call, __MODULE__, :fail_then_halt, []}},
      {2, {:call, __MODULE__, :fail_then_run, [config()]}},
      {1, {:call, __MODULE__, :fail_unstartable_then_run, [other(s.spec)]}},
      {2, {:call, __MODULE__, :port_taken, []}},
      {1, {:call, __MODULE__, :mc_dies, []}}
    ])
  end

  def command(_s) do
    frequency([
      {4, {:call, __MODULE__, :run, [config()]}},
      {1, {:call, __MODULE__, :halt, []}}
    ])
  end

  defp config, do: elements([:a, :b])

  def precondition(%{up: up}, {:call, _, name, _})
      when name in [
             :fail,
             :fail_then_halt,
             :fail_then_run,
             :fail_unstartable_then_run,
             :port_taken,
             :mc_dies
           ],
      do: up

  def precondition(_s, _call), do: true

  def next_state(s, _result, {:call, _, :run, [spec]}) do
    if s.up and s.spec == spec,
      do: s,
      else: %{s | spec: spec, up: true, restarts: 0, backoff: first(), orphan: false}
  end

  def next_state(s, _result, {:call, _, :halt, []}), do: %{s | spec: nil, up: false}
  def next_state(s, _result, {:call, _, :fail, []}), do: failed(s)

  def next_state(s, _result, {:call, _, :fail_then_halt, []}),
    do: %{failed(s) | spec: nil, up: false}

  def next_state(s, result, {:call, _, :fail_then_run, [spec]}) do
    s = failed(s)

    if s.spec == spec,
      do: s,
      else: next_state(%{s | up: false}, result, {:call, __MODULE__, :run, [spec]})
  end

  # Runs the other config, so it starts over whatever the failed restarts counted.
  def next_state(s, _result, {:call, _, :fail_unstartable_then_run, [spec]}),
    do: %{s | spec: spec, up: true, restarts: 0, backoff: first(), orphan: false}

  # Down until the next run, which starts it over.
  def next_state(s, _result, {:call, _, :port_taken, []}),
    do: %{s | up: false, restarts: 0, backoff: first()}

  def next_state(s, _result, {:call, _, :mc_dies, []}),
    do: %{s | spec: nil, up: false, restarts: 0, backoff: first(), orphan: true}

  defp failed(s),
    do: %{s | restarts: s.restarts + 1, backoff: min(s.backoff * 2, elem(@backoff, 1))}

  defp first, do: elem(@backoff, 0)

  defp other(:a), do: :b
  defp other(:b), do: :a

  def postcondition(s, {:call, _, :run, [spec]}, seen) do
    same = s.up and s.spec == spec
    restarts = if same, do: s.restarts, else: 0

    # The same config keeps the process; another replaces it.
    running?(seen, restarts) and same == (seen.pid == seen.before)
  end

  # A dead MC's proxy is stopped by the next run, not by a halt, which has no config to
  # know it by.
  def postcondition(%{orphan: true}, {:call, _, :halt, []}, seen),
    do:
      seen.status["state"] == "stopped" and seen.pid == nil and
        seen.alive == [String.to_integer(seen.pidfile)]

  def postcondition(_s, {:call, _, :halt, []}, seen), do: stopped?(seen)

  def postcondition(s, {:call, _, :fail, []}, seen),
    do:
      seen.retry == s.backoff and is_integer(seen.code) and seen.code != 0 and
        seen.pid != seen.before and
        running?(seen, s.restarts + 1)

  def postcondition(s, {:call, _, :fail_then_halt, []}, seen),
    do: seen.retry == s.backoff and stopped?(seen)

  def postcondition(s, {:call, _, :fail_then_run, [spec]}, seen) do
    restarts = if s.spec == spec, do: s.restarts + 1, else: 0

    seen.retry == s.backoff and seen.pid != seen.before and running?(seen, restarts)
  end

  # The restart that could not start waits out the next backoff, and leaves nothing
  # running: only the proxy the run started is up.
  def postcondition(s, {:call, _, :fail_unstartable_then_run, [_spec]}, seen),
    do:
      seen.retry == s.backoff and seen.retry_failed == min(s.backoff * 2, elem(@backoff, 1)) and
        seen.pid != seen.before and running?(seen, 0)

  # The process that found its port taken is not tried again: nothing waits to restart
  # it and nothing it started runs. It is the restart, or the process that ran when it
  # had not reached its listener yet.
  def postcondition(s, {:call, _, :port_taken, []}, seen) do
    restarted = if seen.retry == :at_start, do: 0, else: 1

    seen.retry in [:at_start, s.backoff] and
      match?(%{"state" => "failed", "pid" => nil, "taken" => true}, seen.status) and
      seen.status["restarts"] == s.restarts + restarted and seen.timer == nil and
      seen.alive == [] and seen.pidfile == nil
  end

  # The proxy it ran is still up, and no supervisor knows it.
  def postcondition(_s, {:call, _, :mc_dies, []}, seen),
    do: seen.status["state"] == "stopped" and seen.alive == [seen.before]

  defp running?(seen, restarts) do
    seen.status["state"] == "running" and seen.status["restarts"] == restarts and
      seen.alive == [seen.pid] and
      seen.pidfile == "#{seen.pid}" and length(seen.status["lines"]) <= 20
  end

  defp stopped?(seen),
    do:
      seen.status["state"] == "stopped" and seen.status["pid"] == nil and seen.alive == [] and
        seen.pidfile == nil

  # -- Commands ------------------------------------------------------------------

  def run(name) do
    before = current()
    Proxy.run(spec(name))
    seen(before)
  end

  def halt do
    before = current()
    Proxy.halt()
    seen(before)
  end

  def fail do
    before = fail_now()
    {retry, code} = await_restarting()
    await_state("running")
    seen(before) |> Map.merge(%{retry: retry, code: code})
  end

  def fail_then_halt do
    before = fail_now()
    {retry, _code} = await_restarting()
    Proxy.halt()
    seen(before) |> Map.put(:retry, retry)
  end

  # The same config waits out its backoff; another starts at once.
  def fail_then_run(name) do
    before = fail_now()
    {retry, _code} = await_restarting()
    status = Proxy.run(spec(name))
    if status["state"] == "restarting", do: await_state("running")
    seen(before) |> Map.put(:retry, retry)
  end

  # The binary is gone as the proxy fails, so its restart cannot start; it is back for
  # the run of the other config.
  def fail_unstartable_then_run(name) do
    File.rm!(fake_binary())
    before = fail_now()
    {retry, _code} = await_restarting()
    {retry_failed, _code} = await_restarting()
    put_binary()
    Proxy.run(spec(name))
    seen(before) |> Map.merge(%{retry: retry, retry_failed: retry_failed})
  end

  # The proxy fails, and its restart finds the config's port held by another program. A
  # process reported running may not have reached its listener yet, though: then it
  # finds the port taken itself (`:at_start`), before the signal, with no restart.
  def port_taken do
    # Flushed before the marker: a proxy that reads it as it starts reports `failed` at
    # once, and a flush after would throw that report away.
    flush()
    before = current()
    marker = Path.join(Process.get(:home), "fake-taken-#{@port}")
    File.write!(marker, "")
    signal_fail(before)

    retry =
      receive do
        {:cliproxyapi_proxy, %{"state" => "restarting"} = status} ->
          await_state("failed")
          status["retryInMs"]

        {:cliproxyapi_proxy, %{"state" => "failed"}} ->
          :at_start
      after
        @wait_ms -> :timeout
      end

    File.rm!(marker)
    timer = :sys.get_state(Proxy).timer
    seen(before) |> Map.merge(%{retry: retry, timer: timer})
  end

  def mc_dies do
    before = current()
    proxy = Process.whereis(Proxy)
    ref = Process.monitor(proxy)
    Process.exit(proxy, :kill)
    receive do: ({:DOWN, ^ref, :process, _, _} -> :ok)
    start_proxy()
    seen(before)
  end

  # -- Helpers -------------------------------------------------------------------

  defp start_proxy do
    {:ok, _} = GenServer.start(Proxy, nil, name: Proxy)
    flush()
  end

  # A copy of the fake in the scratch home, so a command can take it away.
  defp fake_binary, do: Path.join(Process.get(:home), "cli-proxy-api")

  defp put_binary do
    File.cp!(@binary, fake_binary())
    File.chmod!(fake_binary(), 0o755)
  end

  defp put_config(home),
    do:
      File.write!(
        Path.join(home, "config.yaml"),
        JSON.encode!(%{"server" => %{"host" => "127.0.0.1", "port" => @port}})
      )

  defp spec(name) do
    home = Process.get(:home)

    %{
      binary: fake_binary(),
      args: ["-config", Path.join(home, "config.yaml")],
      env: %{"MANAGEMENT_PASSWORD" => password(name), "WRITABLE_PATH" => home},
      cd: home,
      pidfile: Path.join(home, "cli-proxy-api.pid"),
      port: @port
    }
  end

  defp password(name), do: "secret-#{name}"

  defp current, do: Proxy.status()["pid"]

  # Makes the proxy fail: it exits 3, or by the signal when it has not set its trap yet.
  defp fail_now do
    flush()
    pid = current()
    signal_fail(pid)
    pid
  end

  defp signal_fail(pid), do: System.cmd("kill", ["-USR1", to_string(pid)])

  defp await_restarting do
    receive do
      {:cliproxyapi_proxy, %{"state" => "restarting"} = status} ->
        {status["retryInMs"], status["code"]}
    after
      @wait_ms -> {:timeout, :timeout}
    end
  end

  defp await_state(state) do
    receive do
      {:cliproxyapi_proxy, %{"state" => ^state}} -> :ok
    after
      @wait_ms -> :timeout
    end
  end

  # What the proxy is now: its status, which of the processes started so far still
  # run, and its pidfile.
  defp seen(before) do
    status = Proxy.status()
    if status["pid"], do: Process.put(:pids, Enum.uniq([status["pid"] | Process.get(:pids)]))
    pids = Enum.uniq(Enum.reject([before | Process.get(:pids)], &is_nil/1))
    Process.put(:pids, pids)

    pidfile =
      case File.read(Path.join(Process.get(:home), "cli-proxy-api.pid")) do
        {:ok, text} -> String.trim(text)
        _ -> nil
      end

    flush()

    %{
      status: status,
      pid: status["pid"],
      before: before,
      alive: pids |> Enum.filter(&alive?/1) |> Enum.sort(),
      pidfile: pidfile
    }
  end

  defp alive?(pid),
    do: match?({_, 0}, System.cmd("kill", ["-0", to_string(pid)], stderr_to_stdout: true))

  defp flush do
    receive do
      {:cliproxyapi_proxy, _} -> flush()
    after
      0 -> :ok
    end
  end

  # Stops the supervisor, then any process it started that still runs (a dead MC's
  # proxy), by the pids it reported, and waits for each to go.
  defp cleanup do
    if proxy = Process.whereis(Proxy) do
      ref = Process.monitor(proxy)
      GenServer.stop(proxy)
      receive do: ({:DOWN, ^ref, :process, _, _} -> :ok)
    end

    for pid <- Process.get(:pids, []), alive?(pid) do
      System.cmd("kill", ["-TERM", to_string(pid)])
      await_gone(pid, 100)
    end

    flush()
  end

  defp await_gone(pid, 0), do: System.cmd("kill", ["-KILL", to_string(pid)])

  defp await_gone(pid, tries) do
    if alive?(pid) do
      Process.sleep(20)
      await_gone(pid, tries - 1)
    end
  end
end

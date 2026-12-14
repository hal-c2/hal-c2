defmodule HalC2.DiagnosticsPropTest do
  @moduledoc """
  The laws of `HalC2.Diagnostics`' pure parts: a history request is always held to a window
  of one second to an hour with a bucket of one second up to that window, a counter only ever
  adds a non-negative amount that is at most its own movement, nothing across a long gap or a
  backwards step, and host CPU use is blank or within 0..1, and blank when the core count
  changed. A request payload missing a field or holding one of the wrong type is refused with a
  message, never crashed on. The sampler process is covered by `features/mc/platform/diagnostics.feature`.
  """
  use ExUnit.Case, async: true
  use PropCheck

  alias HalC2.Diagnostics

  property "a history request is held to what the MC keeps" do
    forall {window, bucket} <-
             {oneof([non_neg_integer(), float()]), oneof([non_neg_integer(), float()])} do
      {window_used, bucket_used} = Diagnostics.history_bounds(window, bucket)

      window_used in 1_000..3_600_000 and bucket_used in 1_000..window_used and
        Diagnostics.history_bounds(window_used, bucket_used) == {window_used, bucket_used}
    end
  end

  property "a counter adds its movement, or nothing" do
    forall {earlier, later, gap} <- {non_neg_integer(), non_neg_integer(), non_neg_integer()} do
      added = Diagnostics.counter_delta(earlier, later, gap)

      added >= 0 and (added == 0 or (added == later - earlier and gap <= 60_000))
    end
  end

  property "CPU use is blank or a share, and blank across a change of cores" do
    forall {idle, total, cores} <- {non_neg_integer(), non_neg_integer(), pos_integer()} do
      first = {idle, total, cores}
      second = {idle + 40, total + 100, cores}
      share = Diagnostics.cpu_share(first, second)

      is_float(share) and share >= 0.0 and share <= 1.0 and
        Diagnostics.cpu_share(first, {idle + 40, total + 100, cores + 1}) == nil and
        Diagnostics.cpu_share(first, first) == nil
    end
  end

  property "a provider log keeps no credential, and redacting twice changes nothing" do
    forall {key, secret} <-
             {oneof(~w(authorization apiKey api_key accessToken password clientSecret)),
              non_empty(list(range(?a, ?z)))} do
      secret = "sk-" <> to_string(secret)

      event = %{
        "params" => %{
          key => %{"value" => secret},
          "list" => [%{"note" => "Bearer " <> secret}],
          "line" => "curl -H 'Authorization: Bearer " <> secret <> "' x"
        }
      }

      redacted = HalC2.ProviderLog.redact(event)

      not String.contains?(JSON.encode!(redacted), secret) and
        HalC2.ProviderLog.redact(redacted) == redacted
    end
  end

  # A field of a request payload: left out, of the contract's type, or anything at all.
  defp field(good), do: oneof([:absent, good, resize(4, term())])

  defp payload(fields) do
    let values <- fixed_list(Enum.map(fields, fn {_name, good} -> field(good) end)) do
      fields
      |> Enum.map(&elem(&1, 0))
      |> Enum.zip(values)
      |> Enum.reject(&(elem(&1, 1) == :absent))
      |> Map.new()
    end
  end

  defp history_payload,
    do: payload([{"windowMs", non_neg_integer()}, {"bucketMs", non_neg_integer()}])

  defp signal_payload,
    do:
      payload([
        {"pid", pos_integer()},
        {"startTimeMs", non_neg_integer()},
        {"signal", oneof(["SIGINT", "SIGKILL"])}
      ])

  # The contract's input types (`ServerSignalProcessInput`, `ServerProcessResourceHistoryInput`)
  # bar a payload from reaching the sampler or `kill`; history sizes are held, not refused.
  defp well_formed?(:history, %{"windowMs" => _, "bucketMs" => _}), do: true

  defp well_formed?(:signal, %{"pid" => pid, "startTimeMs" => started, "signal" => _}),
    do: is_integer(pid) and pid > 0 and is_integer(started) and started >= 0

  defp well_formed?(_kind, _payload), do: false

  property "a malformed diagnostics request is refused with a message, not crashed on" do
    forall {method, kind, input} <-
             oneof([
               {"server.getProcessResourceHistory", :history, history_payload()},
               {"server.getResourceTelemetryHistory", :history, history_payload()},
               {"server.signalProcess", :signal, signal_payload()},
               {oneof(~w(server.getProcessResourceHistory server.signalProcess)), :none,
                resize(4, oneof([list(term()), binary(), integer()]))}
             ]) do
      # A well-formed request samples or signals: the scenarios cover those.
      implies not well_formed?(kind, input) do
        match?({:error, message} when is_binary(message), HalC2.Rpc.handle(method, input))
      end
    end
  end
end

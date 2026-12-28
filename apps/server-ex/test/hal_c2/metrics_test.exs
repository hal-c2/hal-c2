defmodule HalC2.MetricsTest do
  use ExUnit.Case, async: false

  alias HalC2.Web.Protocol

  setup do
    test = self()
    handler = {__MODULE__, make_ref()}

    :ok =
      :telemetry.attach(
        handler,
        [:hal_c2, :request, :stop],
        fn _event, _measurements, meta, _config -> send(test, {:ended, meta}) end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler) end)
  end

  # A subscription is counted under the shape's type as its client sent it, including the
  # shapes whose decoded name is not that type camelized.
  for {type, fields} <- [
        {"openShell", %{}},
        {"plugin", %{"id" => "tracker", "topic" => "board"}},
        {"resourceTelemetry", %{}},
        {"scheduledTasks", %{}}
      ] do
    test "a #{type} subscription is counted as #{type}" do
      mc = Atom.to_string(node())
      shape = Map.merge(%{"type" => unquote(type), "mc" => mc}, unquote(Macro.escape(fields)))
      frame = JSON.encode!(%{"t" => "sub", "id" => 1, "shape" => shape})
      {:ok, {:sub, 1, decoded, _resume}} = Protocol.decode(frame, [node()])

      HalC2.Metrics.subscription_started(1, decoded)
      HalC2.Metrics.subscription_ended(1, "success")

      assert_received {:ended, %{kind: :subscription, method: unquote(type), outcome: "success"}}
    end
  end

  test "a turn someone stopped, user or agent, is counted as an interrupt" do
    test = self()
    handler = {__MODULE__, make_ref()}

    :ok =
      :telemetry.attach(
        handler,
        [:hal_c2, :provider, :turn, :stop],
        fn _event, _measurements, meta, _config -> send(test, {:turn, meta}) end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler) end)

    for {status, outcome} <- [
          {"completed", "success"},
          {"interrupted", "interrupt"},
          {"cancelled", "interrupt"},
          {"failed", "failure"}
        ] do
      # Other tests' turns end meanwhile; the provider marks this one's.
      HalC2.Metrics.turn("metrics-#{status}", nil, status, 0)
      provider = "metrics-#{status}"
      assert_received {:turn, %{provider: ^provider, outcome: ^outcome}}
    end
  end
end

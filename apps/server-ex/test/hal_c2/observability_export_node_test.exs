for file <- ~w(exporter export_node) do
  Code.require_file("../../../../plugins/observability/mc/#{file}.ex", __DIR__)
end

defmodule HalC2.ObservabilityExportNodeTest do
  @moduledoc """
  The observability plugin's `observability.exportTraces` node
  (`HalC2Plugins.Observability.ExportNode`, in `plugins/observability/mc`):
  an endpoint it is given, one it falls back to, and neither. The plugin as
  a whole runs through `features/settings/observability.feature`; the
  `HalC2.Plugins` name is stood in for here, answering the one setting the
  node reads.
  """
  use ExUnit.Case, async: false

  alias HalC2Plugins.Observability.ExportNode

  defmodule Collector do
    @moduledoc false
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, pid) do
      {:ok, body, conn} = read_body(conn)
      send(pid, {:collected, body})
      send_resp(conn, 200, "{}")
    end
  end

  defmodule SettingHost do
    @moduledoc false
    use GenServer

    def start_link(value), do: GenServer.start_link(__MODULE__, value, name: HalC2.Plugins)

    @impl GenServer
    def init(value), do: {:ok, value}

    @impl GenServer
    def handle_call({:setting, "observability", "otlpTracesUrl"}, _from, value),
      do: {:reply, {:ok, value}, value}

    def handle_call(_other, _from, value),
      do: {:reply, {:error, "The plugin observability is off."}, value}
  end

  setup do
    {:ok, _} = Application.ensure_all_started(:inets)
    pid = start_supervised!({Bandit, plug: {Collector, self()}, port: 0, ip: :loopback})
    {:ok, {_ip, port}} = ThousandIsland.listener_info(pid)
    %{url: "http://127.0.0.1:#{port}/v1/traces"}
  end

  test "a whitespace-padded address on the node exports to the trimmed address", %{url: url} do
    assert {:ok, %{}} =
             ExportNode.run(
               %{"payload" => %{"resourceSpans" => []}},
               %{"url" => "  #{url} "},
               %{}
             )

    assert_receive {:collected, body}, 5_000
    assert %{"resourceSpans" => []} = JSON.decode!(body)
  end

  test "a whitespace-padded plugin endpoint is the address when the node names none", %{
    url: url
  } do
    start_supervised!({SettingHost, "\t#{url}\n"})

    assert {:ok, %{}} = ExportNode.run(%{"payload" => %{"x" => 1}}, %{"url" => ""}, %{})
    assert_receive {:collected, body}, 5_000
    assert %{"x" => 1} = JSON.decode!(body)
  end

  test "with no endpoint anywhere the node answers its error instead of exporting" do
    start_supervised!({SettingHost, ""})

    assert {:error, message} = ExportNode.run(%{"payload" => %{}}, %{"url" => ""}, %{})

    assert message ==
             "No collector to export to: give the node an address, or set the observability plugin's OTLP traces endpoint."

    refute_received {:collected, _}
  end

  test "a whitespace-only address is no endpoint, and names the same error" do
    assert {:error, message} = ExportNode.run(%{"payload" => %{}}, %{"url" => "   "}, %{})

    assert message =~ "No collector to export to"
    refute_received {:collected, _}
  end
end

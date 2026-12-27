for file <- ~w(exporter export_node observability),
    do: Code.require_file("../../../../plugins/observability/mc/#{file}.ex", __DIR__)

defmodule HalC2.ObservabilityPluginPropTest do
  @moduledoc """
  The observability plugin (`HalC2Plugins.Observability`, its real package code) against
  a model of its settings and of OpenTelemetry's own switch, `OTEL_SDK_DISABLED`: the
  user points traces at one of two collectors or at none, the MC's environment changes,
  the plugin restarts, clients' spans arrive, and the user tests an address. The
  collectors are a listener of the case's own on loopback. The promises checked:

    * spans reach the endpoint of the moment and nothing else, and none while the switch
      was true as the plugin last started; a change of the environment counts from the
      next start;
    * the status clients are shown says export is on exactly when spans would be sent;
    * a test reaches the address it was asked to, the switch off or on, and carries the
      export headers only to the endpoint they are for.
  """
  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2Plugins.Observability

  @moduletag timeout: :infinity

  @variable "OTEL_SDK_DISABLED"
  @spans %{"resourceSpans" => [%{"scopeSpans" => []}]}

  defmodule Collector do
    @moduledoc false
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, table) do
      {:ok, body, conn} = read_body(conn)
      key? = get_req_header(conn, "x-key") != []
      :ets.insert(table, {System.unique_integer([:monotonic]), conn.request_path, key?, body})
      send_resp(conn, 200, "{}")
    end
  end

  @tag :capture_log
  property "spans go where the settings and the standard switch say, and headers with them",
    numtests: HalC2.Prop.numtests(100),
    max_size: 30 do
    previous = System.get_env(@variable)
    {:ok, _} = Application.ensure_all_started(:inets)
    table = :ets.new(__MODULE__, [:public, :ordered_set, :named_table])
    server = start_supervised!({Bandit, plug: {Collector, table}, port: 0, ip: :loopback})
    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)
    :ets.insert(table, {:port, port})

    on_exit(fn -> put_variable(previous) end)

    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            put_variable(nil)
            HalC2.Prop.start_services([{Observability, %{}}])
            {history, state, result} = run_commands(__MODULE__, cmds)
            HalC2.Prop.stop_services()

            (result == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  # --- the model -----------------------------------------------------------------------

  # `variable`: the environment now; `off`: whether it was true as the plugin started.
  @impl true
  def initial_state, do: %{variable: nil, off: false, endpoint: nil}

  @impl true
  def command(state) do
    frequency([
      {2, {:call, __MODULE__, :set_variable, [oneof([nil, "", "true", "TRUE", "false", "1"])]}},
      {2, {:call, __MODULE__, :restart, []}},
      {2, {:call, __MODULE__, :point, [oneof([nil, "a", "b"])]}},
      {4, {:call, __MODULE__, :export, [state.endpoint]}},
      {2, {:call, __MODULE__, :status, [state.endpoint]}},
      {3, {:call, __MODULE__, :try_endpoint, [state.endpoint, oneof([nil, "a", "b"])]}}
    ])
  end

  @impl true
  def precondition(state, {:call, _, call, [endpoint | _]})
      when call in [:export, :status, :try_endpoint],
      do: state.endpoint == endpoint

  def precondition(_state, _call), do: true

  @impl true
  def next_state(state, _result, {:call, _, :set_variable, [value]}),
    do: %{state | variable: value}

  def next_state(state, _result, {:call, _, :restart, []}),
    do: %{state | off: state.variable in ["true", "TRUE"]}

  def next_state(state, _result, {:call, _, :point, [endpoint]}),
    do: %{state | endpoint: endpoint}

  def next_state(state, _result, _call), do: state

  @impl true
  def postcondition(state, {:call, _, :export, [endpoint]}, result) do
    if endpoint == nil or state.off,
      do: result == {:ok, []},
      else: result == {:ok, [{"/" <> endpoint, true, @spans}]}
  end

  def postcondition(state, {:call, _, :status, [endpoint]}, result),
    do: result == (endpoint != nil and not state.off)

  def postcondition(_state, {:call, _, :try_endpoint, [endpoint, typed]}, result) do
    case typed || endpoint do
      nil ->
        match?({{:error, _}, []}, result)

      to ->
        match?(
          {{:ok, %{"result" => "connected"}}, [{"/" <> ^to, key?, %{"resourceSpans" => []}}]}
          when key? == (to == endpoint),
          result
        )
    end
  end

  def postcondition(_state, _call, _result), do: true

  # --- the commands ------------------------------------------------------------------------

  def set_variable(value), do: put_variable(value)
  def restart, do: HalC2.Prop.restart_service(Observability)

  # As the host does: the running plugin is handed its new settings.
  def point(endpoint), do: GenServer.call(Observability, {:settings, settings(endpoint)})

  def export(endpoint),
    do: reached(fn -> Observability.export_traces(@spans, %{settings: settings(endpoint)}) end)

  def status(endpoint),
    do: Observability.trace_export_status(%{settings: settings(endpoint)})["tracesEnabled"]

  def try_endpoint(endpoint, typed) do
    input = %{"signal" => "traces", "url" => typed && url(typed)}
    reached(fn -> Observability.call("test", input, %{settings: settings(endpoint)}) end)
  end

  # What `fun` answers and the requests that reached the collectors meanwhile.
  defp reached(fun) do
    clear()
    answer = fun.()

    requests =
      for {at, path, key?, body} <- :ets.tab2list(__MODULE__),
          is_integer(at),
          do: {path, key?, JSON.decode!(body)}

    {answer, requests}
  end

  defp clear,
    do: :ets.select_delete(__MODULE__, [{{:"$1", :_, :_, :_}, [{:is_integer, :"$1"}], [true]}])

  defp settings(nil), do: %{"otlpTracesUrl" => "", "otlpHeaders" => "x-key=k"}

  defp settings(endpoint),
    do: %{"otlpTracesUrl" => url(endpoint), "otlpHeaders" => "x-key=k"}

  defp url(endpoint) do
    [{:port, port}] = :ets.lookup(__MODULE__, :port)
    "http://127.0.0.1:#{port}/#{endpoint}"
  end

  defp put_variable(nil), do: System.delete_env(@variable)
  defp put_variable(value), do: System.put_env(@variable, value)
end

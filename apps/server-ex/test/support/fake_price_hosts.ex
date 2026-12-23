defmodule HalC2.Test.FakePriceHosts do
  @moduledoc """
  A server in place of the two addresses model prices come from: `/raw` is the usual one
  and `/api` GitHub's API. Each answers what `answer/2` last set, and `asked/0` lists the
  requests so far, oldest first, as `{path, headers}`.
  """

  @behaviour Plug

  @doc "Serves both and points the MC at them, with `put_env` (`fun.(key, value)`)."
  def start(put_env) do
    ExUnit.Callbacks.start_supervised!(%{
      id: __MODULE__,
      start: {Agent, :start_link, [fn -> %{answers: %{}, asked: []} end, [name: __MODULE__]]}
    })

    server =
      ExUnit.Callbacks.start_supervised!(
        {Bandit, plug: __MODULE__, port: 0, ip: :loopback, startup_log: false}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    put_env.(:usage_rates_url, "http://127.0.0.1:#{port}/raw")
    put_env.(:usage_rates_fallback_url, "http://127.0.0.1:#{port}/api")
    :ok
  end

  @doc "`path` (\"/raw\" or \"/api\") answers `status` with `body`, sent as JSON unless text."
  def answer(path, status, body) do
    Agent.update(__MODULE__, &put_in(&1, [:answers, path], {status, body}))
  end

  def asked, do: Agent.get(__MODULE__, &Enum.reverse(&1.asked))

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, _opts) do
    asked = {conn.request_path, Map.new(conn.req_headers)}

    {status, body} =
      Agent.get_and_update(__MODULE__, fn state ->
        {Map.get(state.answers, conn.request_path, {404, ""}),
         %{state | asked: [asked | state.asked]}}
      end)

    conn =
      if status in 300..399,
        do: Plug.Conn.put_resp_header(conn, "location", "/elsewhere"),
        else: conn

    Plug.Conn.send_resp(conn, status, if(is_binary(body), do: body, else: JSON.encode!(body)))
  end
end

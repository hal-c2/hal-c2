defmodule HalC2.Test.FakePriceHosts do
  @moduledoc """
  Servers in place of the two addresses model prices come from: `/raw` is the usual one
  and `/api` GitHub's API. Each answers what `answer/3` or `hold/2` last set, and
  `asked/0` lists the requests so far, oldest first, as `{path, headers}`.
  """

  @behaviour Plug

  @doc "Serves both and points the MC at them, with `put_env` (`fun.(key, value)`)."
  def start(put_env) do
    ExUnit.Callbacks.start_supervised!(%{
      id: __MODULE__,
      start: {Agent, :start_link, [fn -> %{answers: %{}, asked: []} end, [name: __MODULE__]]}
    })

    # Each on a port of its own, as they are hosts of their own: the MC's HTTP client
    # queues requests to one address behind each other.
    for {key, path} <- [usage_rates_url: "/raw", usage_rates_fallback_url: "/api"] do
      # One held back is not waited for when the server stops.
      options = [shutdown_timeout: 0]

      server =
        {Bandit,
         plug: __MODULE__,
         port: 0,
         ip: :loopback,
         startup_log: false,
         thousand_island_options: options}
        |> Supervisor.child_spec(id: {__MODULE__, path})
        |> ExUnit.Callbacks.start_supervised!()

      {:ok, {_, port}} = ThousandIsland.listener_info(server)
      put_env.(key, "http://127.0.0.1:#{port}#{path}")
    end

    :ok
  end

  @doc "`path` (\"/raw\" or \"/api\") answers `status` with `body`, sent as JSON unless text."
  def answer(path, status, body) do
    Agent.update(__MODULE__, &put_in(&1, [:answers, path], {status, body}))
  end

  @doc """
  `path` takes a request and stays silent: `test` is sent `{:held, path, pid}`, and `pid`
  answers once it is sent `{:answer, status, body}`.
  """
  def hold(path, test), do: Agent.update(__MODULE__, &put_in(&1, [:answers, path], {:hold, test}))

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

    {status, body} =
      if status == :hold do
        send(body, {:held, conn.request_path, self()})
        receive do: ({:answer, status, body} -> {status, body})
      else
        {status, body}
      end

    conn =
      if status in 300..399,
        do: Plug.Conn.put_resp_header(conn, "location", "/elsewhere"),
        else: conn

    Plug.Conn.send_resp(conn, status, if(is_binary(body), do: body, else: JSON.encode!(body)))
  end
end

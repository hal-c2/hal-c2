defmodule HalC2.Web.Entry do
  @moduledoc """
  The plug Bandit hands every HTTP request to.

  Long-lived requests wait in `HalC2.Pump` without a frame of `HalC2.Web.Router` on
  the stack, so a release upgrade can reload the router while they are open:

    * `/api/device-hub/*` proxies streaming device requests and WebSockets.
    * `POST /mcp` serves MCP tool calls that may wait (`delegate_task` with
      `mode: "wait"`, `hal_c2_thread_wait`).

  Everything else goes straight to `HalC2.Web.Router`.
  """

  @behaviour Plug

  @impl true
  def init(opts), do: opts

  @impl true
  def call(%Plug.Conn{path_info: ["api", "device-hub" | rest], method: method} = conn, _opts)
      when method != "OPTIONS" do
    conn
    |> Plug.Conn.merge_resp_headers(HalC2.Web.Router.cors_headers())
    |> HalC2.Devices.Proxy.serve(rest)
  end

  def call(%Plug.Conn{path_info: ["mcp"], method: "POST"} = conn, _opts) do
    conn
    |> Plug.Conn.merge_resp_headers(HalC2.Web.Router.cors_headers())
    |> HalC2.Mcp.serve()
  end

  def call(conn, opts), do: HalC2.Web.Router.call(conn, opts)
end

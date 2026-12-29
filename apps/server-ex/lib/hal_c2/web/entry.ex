defmodule HalC2.Web.Entry do
  @moduledoc """
  The plug Bandit hands every HTTP request to.

  Long-lived requests wait in `HalC2.Pump` without a frame of `HalC2.Web.Router` on
  the stack, so a release upgrade can reload the router while they are open:

    * `/api/device-hub/*` proxies streaming device requests and WebSockets.
    * `POST /mcp` serves MCP tool calls that may wait (`delegate_task` with
      `mode: "wait"`, `hal_c2_thread_wait`).

  A request to `/mcp` that carries an Origin is refused here with 403, and so is every
  request from another device where the machine's policy lets none connect
  (`HalC2.Web.remote_refusal/1`). Everything else goes straight to `HalC2.Web.Router`.
  """

  @behaviour Plug

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, opts) do
    case HalC2.Web.remote_refusal(conn) do
      nil -> route(conn, opts)
      refusal -> refuse(conn, refusal)
    end
  end

  # The text names the organization of the machine's own policy, and is sent as plain text.
  # sobelow_skip ["XSS.SendResp"]
  defp refuse(conn, refusal) do
    conn
    |> Plug.Conn.put_resp_content_type("text/plain")
    |> Plug.Conn.put_resp_header("cache-control", "no-store")
    |> Plug.Conn.send_resp(403, refusal)
  end

  defp route(%Plug.Conn{path_info: ["api", "device-hub" | rest], method: method} = conn, _opts)
       when method != "OPTIONS" do
    conn
    |> Plug.Conn.merge_resp_headers(HalC2.Web.Router.cors_headers())
    |> HalC2.Devices.Proxy.serve(rest)
  end

  # The MCP transport serves no browser page: a request with an Origin (a preflight
  # too) is refused before credentials or CORS answer it, as the MCP spec asks, so a
  # page learns nothing of sign-in. Agents' MCP clients send none.
  defp route(%Plug.Conn{path_info: ["mcp"]} = conn, opts) do
    cond do
      Plug.Conn.get_req_header(conn, "origin") != [] ->
        conn
        |> Plug.Conn.put_resp_header("cache-control", "no-store")
        |> Plug.Conn.send_resp(403, "")

      conn.method == "POST" ->
        conn
        |> Plug.Conn.merge_resp_headers(HalC2.Web.Router.cors_headers())
        |> HalC2.Mcp.serve()

      true ->
        HalC2.Web.Router.call(conn, opts)
    end
  end

  defp route(conn, opts), do: HalC2.Web.Router.call(conn, opts)
end

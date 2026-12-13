defmodule HalC2.Web.SocketRpcSpanTest do
  use ExUnit.Case, async: false

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    previous = for key <- [:home, :trace], do: {key, Application.fetch_env(:hal_c2, key)}
    host = System.get_env("HAL_C2_DESKTOP_HOST")
    Application.put_env(:hal_c2, :home, dir)
    Application.put_env(:hal_c2, :trace, true)
    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})

    start_supervised!(
      Supervisor.child_spec({Registry, keys: :duplicate, name: HalC2.Traces.Registry},
        id: :registry
      )
    )

    on_exit(fn ->
      if host,
        do: System.put_env("HAL_C2_DESKTOP_HOST", host),
        else: System.delete_env("HAL_C2_DESKTOP_HOST")

      for {key, previous} <- previous do
        case previous do
          {:ok, value} -> Application.put_env(:hal_c2, key, value)
          :error -> Application.delete_env(:hal_c2, key)
        end
      end
    end)

    {:push, _hello, state} = HalC2.Web.Socket.init([])
    %{state: state}
  end

  defp rpc(state, method, payload \\ %{}) do
    frame = %{"t" => "rpc", "id" => 1, "environment" => "env", "method" => method}

    {:ok, _state} =
      HalC2.Web.Socket.handle_in(
        {JSON.encode!(Map.put(frame, "payload", payload)), [opcode: :text]},
        state
      )

    assert_receive {:rpc_reply, 1, reply}
    reply
  end

  # Found by review on #2392: these replies are made by the socket itself, past the path
  # that traces the rest.
  test "a request refused for its scopes is a span", %{state: state} do
    :ok = HalC2.Traces.subscribe("ws.rpc.server.updateServer")

    assert {:error, %{"_tag" => "EnvironmentScopeRequiredError"}} =
             rpc(%{state | scopes: []}, "server.updateServer")

    assert_receive {:hal_c2_span, "ws.rpc.server.updateServer", _}, 5_000
  end

  test "the desktop app's update report is a span", %{state: state} do
    System.put_env("HAL_C2_DESKTOP_HOST", "1")
    %{id: session} = HalC2.Auth.issue_session(HalC2.Store.path(), "desktop-bootstrap")
    :ok = HalC2.Traces.subscribe("ws.rpc.server.reportDesktopUpdateStatus")

    assert {:ok, %{}} =
             rpc(%{state | session: session}, "server.reportDesktopUpdateStatus", %{
               "status" => "idle"
             })

    assert_receive {:hal_c2_span, "ws.rpc.server.reportDesktopUpdateStatus", _}, 5_000
  end
end

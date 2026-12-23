defmodule HalC2.Cluster.CommandTest do
  # The MC's home, port and `tailscale` are application config.
  use ExUnit.Case, async: false

  alias HalC2.Test.{CallTrace, FakeTailscale}
  alias HalC2.Test.Mc.World

  @moduletag :tmp_dir

  # An MC with no cluster running and a `tailscale` that only fails: the invite is refused,
  # once the request has been sent.
  setup %{tmp_dir: dir} do
    for {key, value} <- [home: dir, host: "127.0.0.1", port: 0], do: World.put_app_env(key, value)
    World.put_app_env(:tailscale_command, FakeTailscale.command(Path.join(dir, "none.json")))
    :persistent_term.erase({HalC2.Web, :token})
    on_exit(fn -> :persistent_term.erase({HalC2.Web, :token}) end)

    {:ok, {_ip, port}} = ThousandIsland.listener_info(start_supervised!(HalC2.Web))
    File.mkdir_p!(Path.dirname(HalC2.RuntimeRecord.path()))
    File.write!(HalC2.RuntimeRecord.path(), JSON.encode!(HalC2.RuntimeRecord.record()))
    %{url: ~c"http://127.0.0.1:#{port}/api/cluster/invite"}
  end

  # The MC answers only once its tailnet address does; a command that gave up first would
  # leave the user without the link and the mapping made.
  test "an invite over Tailscale is waited for as long as publishing takes", %{url: url} do
    assert waits(["invite"], url) == 30_000
    assert waits(["invite", "--tailscale"], url) == 30_000 + HalC2.TailscaleServe.longest_ms()
  end

  # How long the command `args` waits for the MC's answer from `url`.
  defp waits(args, url) do
    CallTrace.calls({:httpc, :request, 4}, [[:post, {url, :_, :_, :_}, :_, :_]])
    Task.await(Task.async(fn -> HalC2.Cluster.Command.command(args) end), :infinity)
    CallTrace.delivered()

    assert_received {:trace, _, :call, {:httpc, :request, [:post, _, [timeout: ms], _]}}
    ms
  end
end

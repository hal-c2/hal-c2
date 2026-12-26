defmodule HalC2.Steps.Preview.Remote do
  @moduledoc """
  Steps for `features/preview/remote.feature`: browser tabs, local server
  suggestions and agent browser hosts of another MC, reached through a socket
  on this one.

  The second MC is a `:peer` VM running the whole app (`context.peer`); both
  run on this machine, so the second MC's "machine" is told apart by the
  `ss` or `lsof` it runs, which lists only its own dev server.
  """
  use Cucumber.StepDefinition
  import HalC2.Test.Shell, only: [sh: 1]
  import ExUnit.Assertions

  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World
  alias HalC2.Test.WsClient

  @sub 91
  @remote_thread "th-remote"

  # --- tabs on another MC ------------------------------------------------------------------

  step "the client is connected to one MC of a cluster", context do
    cluster(context)
  end

  # The second MC outlives the two parting: it is held over stdio.
  step "the desktop is connected to one MC of a cluster", context do
    {controller, peer} = start_peer(context, %{connection: :standard_io})
    context |> joined(peer) |> Map.put(:peer_controller, controller)
  end

  step "a thread on a second MC has browser tabs", context do
    {:ok, %{"tabId" => tab}} =
      :erpc.call(context.peer, HalC2.Preview, :open, [
        %{"threadId" => @remote_thread, "url" => "http://localhost:5173/"}
      ])

    Map.put(context, :tab, tab)
  end

  step "the client watches the second MC's browser tabs", context do
    client = context |> World.client() |> watch(%{"type" => "preview"}, context.peer) |> ping()
    World.put_client(context, "default", client)
  end

  step "it receives the second MC's tab changes as they happen", context do
    %{peer: peer, tab: tab} = context
    url = "http://localhost:5173/cart"
    input = %{"threadId" => @remote_thread, "tabId" => tab, "url" => url}
    {:ok, _} = :erpc.call(peer, HalC2.Preview, :navigate, [input])
    {:ok, %{"serverEpoch" => epoch}} = :erpc.call(peer, HalC2.Preview, :list, [input])

    {frame, _client} =
      Mc.await(World.client(context), fn frame ->
        frame["t"] == "preview" and frame["id"] == @sub and frame["event"]["tabId"] == tab
      end)

    assert %{"threadId" => @remote_thread, "serverEpoch" => ^epoch} = frame["event"]
    assert frame["event"]["snapshot"]["navStatus"]["url"] == url
    # This MC's own tabs have their own run.
    Mc.ensure(HalC2.Preview)

    assert HalC2.Preview.list(%{"threadId" => @remote_thread})
           |> elem(1)
           |> Map.get("serverEpoch") !=
             epoch

    context
  end

  step "the client opens a browser tab for a thread on the second MC", context do
    Mc.ensure(HalC2.Preview)
    input = %{"threadId" => @remote_thread, "url" => "http://localhost:5173/"}

    {reply, client} =
      Mc.call(World.client(context), context.peer_environment, "preview.open", input)

    assert {:ok, %{"tabId" => tab}} = reply

    context
    |> World.put_client("default", client)
    |> Map.put(:tab, tab)
  end

  step "the tab is kept by the second MC", context do
    {:ok, remote} =
      :erpc.call(context.peer, HalC2.Preview, :list, [%{"threadId" => @remote_thread}])

    assert [%{"tabId" => tab}] = remote["sessions"]
    assert tab == context.tab
    {:ok, local} = HalC2.Preview.list(%{"threadId" => @remote_thread})
    assert local["sessions"] == []
    context
  end

  # --- local servers -------------------------------------------------------------------------

  # A server on each "machine"; the second MC's `ss` or `lsof` lists only its own, held by that
  # MC's own process: a process id nothing runs under has no owner to tell, and its server
  # is not suggested.
  step "a dev server is running on the second MC's machine", context do
    dev = serve_html()
    here = serve_html()
    pid = :erpc.call(context.peer, System, :pid, [])
    dir = Mc.tmp_dir(context.mc, "peer-bin")

    for {program, script} <- [
          {"ss",
           "printf 'LISTEN 0 511 127.0.0.1:%s 0.0.0.0:* users:((\"vite\",pid=%s,fd=18))\\n' #{sh(dev)} #{sh(pid)}"},
          {"lsof", "printf 'p%s\\ncvite\\nn127.0.0.1:%s\\n' #{sh(pid)} #{sh(dev)}"}
        ] do
      File.write!(Path.join(dir, program), "#!/bin/sh\n#{script}\n")
      File.chmod!(Path.join(dir, program), 0o755)
    end

    path = :erpc.call(context.peer, System, :get_env, ["PATH"])
    :ok = :erpc.call(context.peer, System, :put_env, ["PATH", dir <> ":" <> path])
    Map.merge(context, %{dev_port: dev, dev_pid: String.to_integer(pid), first_port: here})
  end

  step "the client watches the second MC's local servers", context do
    client = World.client(context) |> watch(%{"type" => "localServers"}, context.peer)

    {frame, client} = Mc.await_local_servers(client, @sub, context.peer)

    context
    |> World.put_client("default", client)
    |> Map.put(:servers, frame["list"]["servers"])
  end

  step "the second MC's dev server is suggested", context do
    url = "http://localhost:#{context.dev_port}"

    assert [%{"port" => port, "url" => ^url, "processName" => "vite", "pid" => pid}] =
             context.servers

    assert port == context.dev_port
    assert pid == context.dev_pid
    context
  end

  step "servers on the first MC's machine are not", context do
    refute Enum.any?(context.servers, &(&1["port"] == context.first_port))
    # This MC's own suggestions do include it.
    Mc.ensure(HalC2.LocalServers)
    # The reply is what the last scan found; the change a scan now brings follows it.
    assert {:ok, %{"servers" => replied}} = HalC2.LocalServers.subscribe(self())

    servers =
      if Enum.any?(replied, &(&1["port"] == context.first_port)) do
        replied
      else
        assert_receive {:hal_c2_local_servers, _, %{"servers" => found}}, 10_000
        found
      end

    assert Enum.any?(servers, &(&1["port"] == context.first_port))
    context
  end

  # --- refusals ------------------------------------------------------------------------------

  step ~r/^the client watches (?<activity>.+) on an MC the server does not know$/,
       %{args: [activity]} = context do
    shape =
      case activity do
        "browser tabs" -> %{"type" => "preview"}
        "local servers" -> %{"type" => "localServers"}
        "agent browser work" -> %{"type" => "previewAutomation", "host" => host("desktop-1")}
      end

    client = World.client(context) |> watch(shape, :nobody@nowhere)
    {frame, client} = Mc.await(client, &(&1["t"] == "error"))

    context
    |> World.put_client("default", client)
    |> Map.put(:error_frame, frame)
  end

  step "the request fails with {string}", %{args: [reason]} = context do
    # A forward's error frame, or another request's RPC reply
    # (`context.reply`, as the linked-threads steps leave it).
    if Map.has_key?(context, :error_frame) do
      assert %{"t" => "error", "reason" => ^reason} = context.error_frame
    else
      assert {:error, _error, _detail} = context.reply
      assert inspect(context.reply) =~ reason
    end

    context
  end

  step "an MC of the cluster has stopped answering", context do
    {_controller, peer} = start_peer(context)
    environment(peer)
    true = :erlang.monitor_node(peer, true)
    :ok = :erpc.call(peer, :init, :stop, [])
    assert_receive {:nodedown, ^peer}, 10_000
    Map.put(context, :peer, peer)
  end

  step "the client watches that MC's browser tabs", context do
    client = World.client(context) |> watch(%{"type" => "preview"}, context.peer)
    {frame, client} = Mc.await(client, &(&1["t"] == "error"), 10_000)

    context
    |> World.put_client("default", client)
    |> Map.put(:error_frame, frame)
  end

  step "the request fails saying the MC is unavailable", context do
    assert %{"id" => @sub, "reason" => "MC unavailable: " <> _} = context.error_frame
    context
  end

  # --- agent browser hosts -------------------------------------------------------------------

  step "an agent runs in a thread on the second MC", context do
    Map.put(context, :scope, %{thread_id: @remote_thread, instance: "codex"})
  end

  step "the desktop offers its browser to the second MC", context do
    offer(context, context.peer)
  end

  # The desktop offers its browser again when told to, as it follows anything else again.
  step "the MCs lose touch and find each other again", context do
    %{peer: peer, peer_controller: controller} = context
    true = Node.monitor(peer, true)
    parted = [node()]
    :ok = :peer.call(controller, HalC2.Test.Parting, :from_browser_hosts, parted, 60_000)
    assert_receive {:nodedown, ^peer}, 30_000
    true = Node.connect(peer)

    resync? = &(&1 == %{"t" => "resync", "id" => @sub})
    {_, client} = Mc.await(World.client(context), resync?, 30_000)
    context |> World.put_client("default", client) |> offer(peer)
  end

  step "the agent's browser actions reach the desktop", context do
    %{peer: peer, scope: scope} = context

    task =
      Task.async(fn ->
        :erpc.call(peer, HalC2.PreviewAutomation, :invoke, [scope, "status", %{}])
      end)

    {request, context} = request(context)
    assert %{"operation" => "status", "threadId" => @remote_thread} = request

    response = %{
      "clientId" => "desktop-1",
      "connectionId" => context.connection_id,
      "requestId" => request["requestId"],
      "ok" => true,
      "result" => %{"tabId" => "tab-1", "url" => "http://localhost:5173/"}
    }

    {{:ok, _}, client} =
      Mc.call(
        World.client(context),
        context.peer_environment,
        "previewAutomation.respond",
        response
      )

    assert {:ok, %{"tabId" => "tab-1"}} = Task.await(task)
    World.put_client(context, "default", client)
  end

  step "a desktop is offering its browser to an MC", context do
    Mc.ensure(HalC2.PreviewAutomation)

    context
    |> Map.put(:scope, %{thread_id: "th-agent", instance: "codex"})
    |> offer(node())
  end

  # With an action in flight, so its fate can be checked.
  step "the desktop's connection to the server closes", context do
    scope = context.scope

    task =
      Task.async(fn -> HalC2.PreviewAutomation.invoke(scope, "click", %{}, tab_id: "tab-1") end)

    {%{"operation" => "click"}, context} = request(context)
    Mint.HTTP.close(World.client(context).conn)

    context
    |> Map.update!(:clients, &Map.delete(&1, "default"))
    |> Map.put(:task, task)
  end

  step "the MC stops sending it the agent's browser actions", context do
    assert {:error,
            %{"_tag" => "PreviewAutomationClientDisconnectedError", "clientId" => "desktop-1"}} =
             Task.await(context.task)

    refute Map.has_key?(:sys.get_state(HalC2.PreviewAutomation).clients, "desktop-1")

    assert {:error, %{"_tag" => "PreviewAutomationNoAvailableHostError"}} =
             HalC2.PreviewAutomation.invoke(context.scope, "click", %{})

    context
  end

  step "any action it had not answered fails as disconnected", context do
    # Awaited by the previous step, which needed the drop to have happened.
    assert :sys.get_state(HalC2.PreviewAutomation).pending == %{}
    context
  end

  step "a client is watching an MC's browser tabs", context do
    Mc.ensure(HalC2.Preview)
    client = context |> World.client() |> watch(%{"type" => "preview"}, node()) |> ping()
    assert map_size(:sys.get_state(HalC2.Preview).watchers) == 1
    World.put_client(context, "default", client)
  end

  step "the client stops watching", context do
    client = context |> World.client() |> Mc.unsub(@sub) |> ping()
    World.put_client(context, "default", client)
  end

  step "the MC stops sending it tab changes", context do
    assert :sys.get_state(HalC2.Preview).watchers == %{}
    {:ok, _} = HalC2.Preview.open(%{"threadId" => "th-local", "url" => "http://localhost:5173/"})
    client = World.client(context) |> WsClient.send_json(%{"t" => "ping"})
    {_pong, skipped, _client} = WsClient.recv_until(client, &(&1["t"] == "pong"))
    assert Enum.filter(skipped, &(&1["t"] == "preview")) == []
    context
  end

  # --- helpers -------------------------------------------------------------------------------

  defp cluster(context), do: joined(context, Mc.start_peer(context.mc))

  defp joined(context, peer) do
    %{"environmentId" => environment} = environment(peer)
    Map.merge(context, %{peer: peer, peer_environment: environment})
  end

  # The peer's environment descriptor, once this MC's shell has it (RPCs route by it).
  defp environment(peer) do
    HalC2.Shell.subscribe(self())

    case List.keyfind(HalC2.Shell.environments(), peer, 0) do
      {^peer, descriptor} ->
        descriptor

      nil ->
        assert_receive {:hal_c2_shell, {:environment, ^peer, descriptor}}, 10_000
        descriptor
    end
  end

  # Like `Mc.start_peer/1`, but its controller outlives the MC (`peer_down:
  # :continue`), so the scenario can stop the MC and still clean up after it:
  # `{controller, mc}`. `options` are more of `:peer.start/1`'s.
  defp start_peer(context, options \\ %{}) do
    unless :erlang.is_alive() do
      {_, 0} = System.cmd("epmd", ["-daemon"])
      name = :"hal_c2_features#{System.unique_integer([:positive])}@127.0.0.1"
      {:ok, _} = :net_kernel.start(name, %{name_domain: :longnames})
    end

    {:ok, peer, name} =
      %{
        name: :"hal_c2_peer#{System.unique_integer([:positive])}",
        host: ~c"127.0.0.1",
        longnames: true,
        peer_down: :continue,
        args:
          Enum.flat_map(:code.get_path(), &[~c"-pa", &1]) ++
            [~c"-setcookie", ~c"#{Node.get_cookie()}"]
      }
      |> Map.merge(options)
      |> :peer.start()

    ExUnit.Callbacks.on_exit(fn -> :peer.stop(peer) end)
    home = Path.join(context.mc.home, "peer-gone")

    HalC2.Test.PeerEnv.start_mc(&:erpc.call(name, &1, &2, &3),
      start_mc: true,
      home: home,
      port: 0
    )

    {peer, name}
  end

  defp watch(client, shape, mc),
    do: Mc.sub(client, @sub, Map.put(shape, "mc", Atom.to_string(mc)))

  defp ping(client) do
    client = WsClient.send_json(client, %{"t" => "ping"})
    {_, client} = Mc.await(client, &(&1["t"] == "pong"))
    client
  end

  defp host(client_id), do: %{"clientId" => client_id, "environmentId" => "env-desktop"}

  defp offer(context, mc) do
    client =
      World.client(context)
      |> watch(%{"type" => "previewAutomation", "host" => host("desktop-1")}, mc)

    {frame, client} =
      Mc.await(client, &(&1["t"] == "previewAutomation" and &1["event"]["type"] == "connected"))

    context
    |> World.put_client("default", client)
    |> Map.put(:connection_id, frame["event"]["connectionId"])
  end

  defp request(context) do
    {frame, client} =
      Mc.await(World.client(context), fn frame ->
        frame["t"] == "previewAutomation" and frame["event"]["type"] == "request"
      end)

    assert frame["event"]["connectionId"] == context.connection_id
    {frame["event"]["request"], World.put_client(context, "default", client)}
  end

  defp serve_html do
    {:ok, listen} =
      :gen_tcp.listen(0, [:binary, ip: {127, 0, 0, 1}, active: false, reuseaddr: true])

    {:ok, port} = :inet.port(listen)
    pid = spawn(fn -> receive(do: (:go -> accept(listen))) end)
    :ok = :gen_tcp.controlling_process(listen, pid)
    send(pid, :go)
    ExUnit.Callbacks.on_exit(fn -> Process.exit(pid, :kill) end)
    port
  end

  defp accept(listen) do
    {:ok, socket} = :gen_tcp.accept(listen)
    _ = :gen_tcp.recv(socket, 0, 1_000)

    :gen_tcp.send(
      socket,
      "HTTP/1.1 200 OK\r\ncontent-type: text/html\r\ncontent-length: 13\r\nconnection: close\r\n\r\n<html></html>"
    )

    :gen_tcp.close(socket)
    accept(listen)
  end
end

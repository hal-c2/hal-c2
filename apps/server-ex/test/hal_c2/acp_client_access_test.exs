defmodule HalC2.AcpClientAccessTest do
  @moduledoc """
  Who is offered client terminals and file writes, and what an agent that waits on a
  terminal is told when the terminals go away.
  """
  use ExUnit.Case, async: false

  alias HalC2.Acp.{ClientAccess, ThreadRuntime}
  alias HalC2.Test.Env

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    Env.put_app(:home, dir)
    Env.put_app(:settings_check_ms, nil)
    Env.put_app(:acp_commands, %{"acme" => ["acme"]})

    file = Path.join(HalC2.Paths.config_dir(), "settings.json")
    File.mkdir_p!(Path.dirname(file))

    File.write!(
      file,
      JSON.encode!(%{
        "providerInstances" => %{
          "acme" => %{"driver" => "acpRegistry", "config" => %{"agentId" => "acme"}},
          "devin" => %{"driver" => "acpRegistry", "config" => %{"agentId" => "devin"}}
        }
      })
    )

    start_supervised!(HalC2.Settings)
    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(HalC2.Streams)
    %{turn: turn(dir)}
  end

  defp turn(dir) do
    %{
      cwd: dir,
      runtime_mode: "full-access",
      interaction_mode: "default",
      contain: nil,
      ids: %{run: "run-1"}
    }
  end

  defp thread(fields) do
    id = "thread-#{System.unique_integer([:positive])}"
    entity = Map.merge(%{"id" => id, "title" => "Acme"}, fields)
    {:ok, _} = HalC2.Streams.commit(id, :thread, [{"thread", id, %{"s" => entity}}])
    id
  end

  # A runtime's state as far as a client request reads it; this test is its connection.
  defp state(turn, client, thread_id \\ "thread") do
    %{
      agent: "acme",
      mode: nil,
      trusted: true,
      thread_id: thread_id,
      conn: self(),
      turn: turn,
      interrupted: false,
      items: %{},
      client: client
    }
  end

  defp request(state, id, method, params) do
    {:noreply, state} =
      ThreadRuntime.handle_info(
        {:json_rpc, self(), {:request, id, method, Map.put(params, "sessionId", "s-1")}},
        state
      )

    state
  end

  defp reply(id) do
    assert_receive {:"$gen_cast", {:respond, ^id, reply}}, 10_000
    reply
  end

  test "a registry agent is offered them, one kept from the machine or its tools is not",
       %{turn: turn} do
    plain = thread(%{})
    assert %{shell: false, grants: []} = ClientAccess.new("acme", turn, plain, nil)
    assert %{shell: true} = ClientAccess.new("devin", turn, plain, nil)

    # An agent with tools of its own.
    for agent <- ["grok", "antigravity", "opencode"],
        do: assert(ClientAccess.new(agent, turn, plain, nil) == nil)

    for sandbox <- [%{contain: %{key: "os"}}, %{sandbox: true}, %{review_sandbox: true}],
        do: assert(ClientAccess.new("acme", Map.merge(turn, sandbox), plain, nil) == nil)

    kept = thread(%{"plugin" => %{"id" => "code-review", "tools" => "plugin"}})
    side = thread(%{"lineage" => %{"sideChat" => true}})
    for id <- [kept, side], do: assert(ClientAccess.new("acme", turn, id, nil) == nil)

    # Nor one whose thread cannot be read to tell.
    :ok = stop_supervised(HalC2.Streams)
    assert ClientAccess.new("acme", turn, plain, nil) == nil
  end

  test "what the user approved for the session is kept over a restart of the agent",
       %{turn: turn} do
    id = thread(%{})
    asks = %{turn | runtime_mode: "approval-required"}

    client =
      state(asks, ClientAccess.new("acme", asks, id, nil))
      |> ClientAccess.asked("r-1", :execute)
      |> ClientAccess.answered("r-1", "acceptForSession")
      |> Map.fetch!(:client)

    assert [{:session, :execute, :any}] = ClientAccess.new("acme", asks, id, client).grants
  end

  for decision <- ["decline", "cancel"] do
    test "a #{decision} grants nothing", %{turn: turn} do
      asks = %{turn | runtime_mode: "approval-required"}

      state =
        state(asks, ClientAccess.new("acme", asks, thread(%{}), nil))
        |> ClientAccess.asked("r-1", :execute)
        |> ClientAccess.answered("r-1", unquote(decision))

      assert %{grants: [], asked: asked} = state.client
      assert asked == %{}
    end
  end

  test "a runtime from before terminals were offered refuses them as it did", %{turn: turn} do
    old = Map.delete(state(turn, nil), :client)

    for state <- [old, state(turn, nil)] do
      assert ^state = request(state, 1, "terminal/create", %{"command" => "true"})

      assert {:error, %{"code" => -32601, "message" => "terminal/create is not supported"}} =
               reply(1)

      assert ^state = state |> ClientAccess.end_turn() |> ClientAccess.gone()
      assert ^state = state |> ClientAccess.stop() |> ClientAccess.asked("r-1", :execute)
    end
  end

  test "each wait is answered once when the terminals' process goes, and its commands end",
       %{turn: turn, tmp_dir: dir} do
    Process.flag(:trap_exit, true)
    id = thread(%{})
    fifo = Path.join(dir, "pid")
    {_, 0} = System.cmd("mkfifo", [fifo])

    state =
      state(turn, ClientAccess.new("acme", turn, id, nil), id)
      |> request(1, "terminal/create", %{
        "command" => "sh",
        "args" => ["-c", "echo $$ > \"$0\"; exec sleep 600", fifo]
      })

    assert {:ok, %{"terminalId" => terminal}} = reply(1)
    os_pid = fifo |> File.read!() |> String.trim() |> String.to_integer()
    named = %{"terminalId" => terminal}
    state = request(state, 2, "terminal/wait_for_exit", named)
    refute_received {:"$gen_cast", {:respond, 2, _}}

    pid = state.client.terminals
    Process.exit(pid, :kill)
    assert_receive {:EXIT, ^pid, :killed} = exit

    # Asked before the runtime heard of it, and after.
    state = request(state, 3, "terminal/output", named)
    {:noreply, state} = ThreadRuntime.handle_info(exit, state)
    state = request(state, 4, "terminal/output", named)

    unknown = "ACP terminal/output received an unknown terminal ID '#{terminal}'."
    for id <- [3, 4], do: assert({:error, %{"message" => ^unknown}} = reply(id))
    assert {:error, %{"code" => -32603}} = reply(2)
    ClientAccess.gone(state)
    refute_received {:"$gen_cast", {:respond, _, _}}
    await_end(os_pid)
  end

  test "nothing the runtime writes to disk holds what a command's environment does",
       %{turn: turn} do
    id = thread(%{})

    state =
      state(turn, ClientAccess.new("acme", turn, id, nil), id)
      |> request(1, "terminal/create", %{
        "command" => "true",
        "env" => [%{"name" => "ACME_VALUE", "value" => "only-the-command-has-this"}]
      })

    assert {:ok, _} = reply(1)
    refute inspect(state, limit: :infinity, printable_limit: :infinity) =~ "only-the-command"
    ClientAccess.stop(state)
  end

  # The guard that ends a killed owner's programs runs beside this test.
  defp await_end(os_pid, tries \\ 500) do
    cond do
      not Exile.Process.Nif.nif_is_os_pid_alive(os_pid) -> :ok
      tries == 0 -> flunk("the command still runs")
      true -> Process.sleep(10) && await_end(os_pid, tries - 1)
    end
  end
end

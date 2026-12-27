defmodule HalC2.AcpSessionSignInTest do
  @moduledoc """
  A registry agent that refuses a thread's session for want of a sign-in and signs in by
  itself (`HalC2.Acp.SessionSignIn`), run as a fake agent.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias HalC2.Acp.SessionSignIn
  alias HalC2.{Orchestration, StreamState}

  @moduletag :tmp_dir
  @tid "session-sign-in-thread"
  @instance "acme-work"
  @fake Path.expand("../support/fake_acme_agent.py", __DIR__)
  @browser %{"id" => "acme-login", "name" => "Log in"}
  @unable "acme is not signed in, and could not sign in by itself."
  @instead "Sign in to it in the provider's settings, then send the message again."

  setup %{tmp_dir: dir} do
    HalC2.Test.Mc.Host.home(%{mc: %{home: dir}})
    work = Path.join(dir, "work")
    File.mkdir_p!(work)
    git = [cd: work, env: [{"GIT_CONFIG_GLOBAL", "/dev/null"}]]
    {_, 0} = System.cmd("git", ~w(init -q -b main), git)
    Application.put_env(:hal_c2, :home, dir)
    Application.put_env(:hal_c2, :acp_registry_url, "http://127.0.0.1:1/registry.json")

    Application.put_env(:hal_c2, :acp_commands, %{
      @instance => ["python3", "-u", @fake, "--control", dir, "--name", "acme"]
    })

    platform = HalC2.Acp.Catalog.platform()
    binary = %{"binary" => %{platform => %{"archive" => "", "cmd" => "./acme"}}}
    agent = %{"id" => "acme", "name" => "acme", "version" => "1.0.0", "distribution" => binary}
    index = {System.system_time(:millisecond), [agent]}
    HalC2.PersistentTerm.put({HalC2.Acp.Catalog, :index}, index)

    File.write!(Path.join(dir, "config.json"), "{}")
    start_supervised!(HalC2.Settings)
    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(HalC2.Streams)
    start_supervised!(HalC2.Shell)
    start_supervised!({Registry, keys: :unique, name: HalC2.Acp.Registry})
    start_supervised!({DynamicSupervisor, name: HalC2.Codex.Supervisor, strategy: :one_for_one})

    on_exit(fn ->
      HalC2.Acp.drop(@instance)

      for key <- ~w(acp_commands acp_registry_url acp_session_sign_in_timeout)a,
          do: Application.delete_env(:hal_c2, key)

      :persistent_term.erase({HalC2.Acp.Catalog, :index})
    end)

    {_, version} = HalC2.Settings.get()

    entry = %{
      "driver" => "acpRegistry",
      "enabled" => true,
      "config" => %{"agentId" => "acme"},
      "environment" => [
        %{"name" => "ACME_API_KEY", "value" => "plain-secret-value", "sensitive" => true}
      ]
    }

    {:ok, _} = HalC2.Settings.put(%{"providerInstances" => %{@instance => entry}}, version)

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.create",
        "threadId" => @tid,
        "projectId" => "project-1",
        "title" => "Sign-in",
        "modelSelection" => %{"instanceId" => @instance, "model" => "acme/fast"},
        "runtimeMode" => "full-access",
        "interactionMode" => "default",
        "worktreePath" => work
      })

    :ok = HalC2.Streams.subscribe(@tid, self(), nil)
    :ok
  end

  describe "choose/2" do
    test "takes the first method the agent runs itself, unless one is set" do
      terminal = %{"id" => "terminal", "type" => "terminal"}
      agent = %{"id" => "agent", "type" => "agent"}

      assert SessionSignIn.choose([terminal, agent, @browser], nil) == {:ok, "agent"}
      assert SessionSignIn.choose([terminal, @browser], nil) == {:ok, "acme-login"}
      assert SessionSignIn.choose([agent, @browser], "acme-login") == {:ok, "acme-login"}
      assert SessionSignIn.choose([terminal], nil) == :none
      assert SessionSignIn.choose([], nil) == :none
      assert SessionSignIn.choose(nil, nil) == :none
      # An agent that lists none is asked with the one that is set, as it may still know it.
      assert SessionSignIn.choose(nil, "mine") == {:ok, "mine"}
    end

    test "refuses a set method the agent lacks or cannot run itself" do
      keys = %{"id" => "keys", "type" => "env_var"}
      assert {:refused, gone} = SessionSignIn.choose([@browser], "gone")
      assert gone == ~s(ACP agent did not advertise configured authentication method "gone")
      assert {:refused, needs} = SessionSignIn.choose([keys], "keys")
      assert needs =~ ~s("keys" requires env_var authentication, which cannot run inside)
    end

    test "passes over what is no method" do
      assert SessionSignIn.choose(["x", %{"id" => 1}, @browser], nil) == {:ok, "acme-login"}
      assert SessionSignIn.choose("x", nil) == :none
      assert {:refused, _} = SessionSignIn.choose(%{}, "mine")
    end
  end

  test "a thread goes on in its own session after the agent signed in again", %{tmp_dir: dir} do
    control(dir, %{"signsInAlone" => true})
    assert {"completed", _} = turn("m0")

    # The agent stops, and its login runs out before the next message.
    [{runtime, _}] = Registry.lookup(HalC2.Acp.Registry, @tid)
    ref = Process.monitor(runtime)
    Process.exit(runtime, :kill)
    assert_receive {:DOWN, ^ref, :process, _, _}, HalC2.Test.Wait.ms()
    File.rm!(Path.join(dir, "acme.auth"))

    assert {"completed", _} = turn("m1")
    assert length(asked(dir, "authenticate")) == 2
    assert [session, session] = for(p <- asked(dir, "session/prompt"), do: p["sessionId"])
  end

  test "a page the agent asks for is declined, and the user is told where to sign in",
       %{tmp_dir: dir} do
    control(dir, %{})
    log = capture_log(fn -> send(self(), turn("m0")) end)
    assert_received {"failed", failure}
    assert failure == "#{@unable} declined. #{@instead}"
    assert log =~ "ACP session sign-in failed: #{@unable} declined."
    assert HalC2.Acp.UrlAuth.action(@instance) == nil
    assert stopped?(dir)
  end

  # Only the user can sign in then, so trying again by itself would fail the same way.
  test "a restart's continuation whose sign-in failed is not tried again", %{tmp_dir: dir} do
    {settings, version} = HalC2.Settings.get()
    settings = Map.put(settings, "continueThreadsAfterServerUpdate", true)
    {:ok, _} = HalC2.Settings.put(settings, version)
    control(dir, %{})
    assert {"failed", _} = turn("m0")
    [run] = StreamState.list(HalC2.Streams.state(@tid), "run")

    assert {"failed", failure} = turn("message:restart-continuation:#{run["id"]}")
    assert failure == "#{@unable} declined. #{@instead}"
    refute HalC2.Orchestration.ContinuationRetry.waiting?(HalC2.Streams.state(@tid))
  end

  test "an agent that never answers is stopped", %{tmp_dir: dir} do
    Application.put_env(:hal_c2, :acp_session_sign_in_timeout, 1000)
    control(dir, %{"silent" => ["authenticate"]})
    assert {"failed", failure} = turn("m0")
    assert failure == "#{@unable} It did not answer in 1 seconds. #{@instead}"
    assert stopped?(dir)
  end

  test "neither a secret nor a device code in its reason is shown or logged", %{tmp_dir: dir} do
    for {reason, said} <- [
          {"key plain-secret-value was refused", " key [REDACTED] was refused."},
          {"Enter WDJB-MJHT to continue", ""}
        ] do
      control(dir, %{"authenticateError" => reason})
      id = "m#{System.unique_integer([:positive])}"
      log = capture_log(fn -> send(self(), turn(id)) end)
      assert_received {"failed", failure}
      assert failure == "#{@unable}#{said} #{@instead}"
      refute log =~ "plain-secret-value"
      refute log =~ "WDJB-MJHT"
    end
  end

  test "an agent that dies signing in fails the turn with how it ended", %{tmp_dir: dir} do
    control(dir, %{"die" => ["authenticate"], "exitCode" => 3, "stderr" => "no keyring\n"})
    assert {"failed", failure} = turn("m0")
    assert failure =~ "ACP process exited with code 3"
    assert failure =~ "no keyring"
  end

  test "a session refused for another reason says why without the secret", %{tmp_dir: dir} do
    refusal = "key plain-secret-value is spent"
    control(dir, %{"auth" => nil, "sessionError" => refusal, "sessionErrorCode" => -32603})
    log = capture_log(fn -> send(self(), turn("m0")) end)
    assert_received {"failed", failure}
    assert failure =~ "key [REDACTED] is spent"
    assert log =~ "failed to start: "
    assert log =~ "key [REDACTED] is spent"
    refute failure <> log =~ "plain-secret-value"
  end

  test "an agent that dies in a turn says how without the secret", %{tmp_dir: dir} do
    panic = "panic: plain-secret-value is spent\n"
    control(dir, %{"auth" => nil, "exitCode" => 3, "stderr" => panic})
    log = capture_log(fn -> send(self(), turn("m0", "crash")) end)
    assert_received {"failed", failure}
    assert failure =~ "exited with code 3"
    assert failure =~ "panic: [REDACTED] is spent"
    refute failure <> log =~ "plain-secret-value"
  end

  test "a prompt the agent refuses fails the turn without the secret", %{tmp_dir: dir} do
    control(dir, %{"auth" => nil, "promptError" => "key plain-secret-value is spent"})
    log = capture_log(fn -> send(self(), turn("m0")) end)
    assert_received {"failed", failure}
    assert failure =~ "key [REDACTED] is spent"
    refute failure <> log =~ "plain-secret-value"
  end

  # The agent as `fields` say, signed in when it was last checked and no longer now: one
  # known to be signed out is not started for a thread.
  defp control(dir, fields) do
    control = Map.merge(%{"auth" => "file", "methods" => [@browser]}, fields)
    File.write!(Path.join(dir, "control.json"), JSON.encode!(%{"acme" => control}))
    File.write!(Path.join(dir, "acme.auth"), "signed in")
    HalC2.Acp.reload(@instance)
    refute HalC2.Acp.signed_out?(@instance)
    File.rm!(Path.join(dir, "acme.auth"))
  end

  defp log(dir), do: dir |> Path.join("acme.log") |> File.read!() |> HalC2.Test.Jsonl.decode()

  defp asked(dir, method) do
    for %{"event" => "request", "method" => ^method, "params" => params} <- log(dir), do: params
  end

  # Whether the process that was asked to sign in ends: `tail --pid` does when it has.
  defp stopped?(dir) do
    [pid] = for %{"method" => "authenticate", "pid" => pid} <- log(dir), do: pid
    wait = ["#{div(HalC2.Test.Wait.ms(), 1000)}", "tail", "--pid=#{pid}", "-s", "0.05"]
    match?({_, 0}, System.cmd("timeout", wait ++ ["-f", "/dev/null"]))
  end

  defp turn(id, text \\ "hello") do
    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "message.dispatch",
        "threadId" => @tid,
        "messageId" => id,
        "text" => text,
        "modelSelection" => %{"instanceId" => @instance, "model" => "acme/fast"}
      })

    await_turn(id)
  end

  defp await_turn(id) do
    state = HalC2.Streams.Server.state(HalC2.Streams.ensure(@tid))
    run = state |> StreamState.list("run") |> Enum.find(&(&1["userMessageId"] == id))

    if run && run["status"] in ~w(completed failed) do
      {run["status"], run["failure"]}
    else
      receive do
        {:hal_c2_stream, @tid, _} -> await_turn(id)
      after
        HalC2.Test.Wait.ms() -> flunk("turn #{id} did not finish")
      end
    end
  end
end

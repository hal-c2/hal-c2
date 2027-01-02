defmodule HalC2.ProviderAuthTest do
  use ExUnit.Case, async: false

  alias HalC2.Test.Wait

  @moduletag :tmp_dir
  @fake_acp Path.expand("../support/fake_acp.py", __DIR__)

  setup %{tmp_dir: dir} do
    auth_file = Path.join(dir, "signed-in")
    Application.put_env(:hal_c2, :home, dir)
    fake = ["python3", "-u", @fake_acp]
    Application.put_env(:hal_c2, :acp_commands, %{"opencode" => fake, "cursor" => fake})
    on_exit(fn -> Application.delete_env(:hal_c2, :acp_commands) end)
    start_supervised!(HalC2.Settings)

    # The agent reads where to keep its sign-in from the instance's environment.
    {:ok, _} =
      HalC2.Settings.put(
        %{
          "providerInstances" => %{
            "opencode" => %{
              "driver" => "opencode",
              "enabled" => true,
              "environment" => [%{"name" => "FAKE_AUTH_FILE", "value" => auth_file}]
            },
            "cursor" => %{
              "driver" => "cursor",
              "enabled" => true,
              "environment" => [%{"name" => "FAKE_AUTH_FILE", "value" => auth_file}]
            }
          }
        },
        elem(HalC2.Settings.get(), 1)
      )

    start_supervised!({Registry, keys: :unique, name: HalC2.ProviderAuth.Registry})

    start_supervised!(
      {DynamicSupervisor, name: HalC2.ProviderAuth.Supervisor, strategy: :one_for_one}
    )

    {:ok, _} = HalC2.ProviderAuth.subscribe("opencode", self())
    assert_receive {:hal_c2_provider_auth, "opencode", %{"methods" => methods}}, Wait.ms()

    assert [%{"id" => "browser", "type" => "agent"}, %{"id" => "cli", "type" => "terminal"}] =
             methods

    HalC2.Acp.forget("opencode")
    on_exit(fn -> HalC2.Acp.forget("opencode") end)
    %{auth_file: auth_file}
  end

  # Review of #1322: every MC's own token was the one owner "local", so the local tools
  # of two MCs in a cluster could answer and see each other's sign-ins.
  test "a client is a different owner on each MC of a cluster" do
    alias HalC2.ProviderAuth
    assert ProviderAuth.owner(nil) == ProviderAuth.owner(nil, node())
    refute ProviderAuth.owner(nil, :a@host) == ProviderAuth.owner(nil, :b@host)
    refute ProviderAuth.owner("s1", :a@host) == ProviderAuth.owner("s1", :b@host)
    refute ProviderAuth.owner(nil, :a@host) == ProviderAuth.owner("own-token", :a@host)
  end

  # A socket's unsubscribe can arrive after the test's registry has stopped (scenario teardown).
  test "unsubscribing once the registry has stopped is a no-op" do
    stop_supervised!(HalC2.ProviderAuth.Registry)

    assert :ok = HalC2.ProviderAuth.unsubscribe("opencode", self())
  end

  # Review of #3794: ending a sign-in waits for its agent to stop, longer than these
  # questions wait, and a turn then started on a login that was going away.
  test "a sign-in process too busy to answer counts as changing" do
    [{server, _}] = Registry.lookup(HalC2.ProviderAuth.Registry, "opencode")
    refute HalC2.ProviderAuth.changing?("opencode")
    :ok = :sys.suspend(server)

    assert [true, true] =
             [&HalC2.ProviderAuth.changing?/1, &HalC2.ProviderAuth.signing_in?/1]
             |> Enum.map(&Task.async(fn -> &1.("opencode") end))
             |> Task.await_many(15_000)

    :ok = :sys.resume(server)
    refute HalC2.ProviderAuth.changing?("opencode")
  end

  # The sign-in dialog closed and opened again at once: the process no one watched any more
  # stopped with the new request unread, and the request failed.
  test "a request that reaches a sign-in process as it stops is answered by a new one" do
    [{server, _}] = Registry.lookup(HalC2.ProviderAuth.Registry, "opencode")
    :ok = :sys.suspend(server)
    :erlang.trace(server, true, [:receive])
    :ok = HalC2.ProviderAuth.unsubscribe("opencode", self())

    test = self()
    again = Task.async(fn -> HalC2.ProviderAuth.subscribe("opencode", test) end)
    assert_receive {:trace, ^server, :receive, {:"$gen_call", _, {:subscribe, _, _}}}, Wait.ms()
    :ok = :sys.resume(server)

    assert {:ok, %{"phase" => "idle"}} = Task.await(again, Wait.ms())
    assert [{new, _}] = Registry.lookup(HalC2.ProviderAuth.Registry, "opencode")
    assert new != server
  end

  # The provider list says whether the agent is signed in, probing it when needed.
  defp auth_status do
    :ok = HalC2.Settings.watch(self())
    flush_provider_changes()
    HalC2.Acp.entry("opencode")
    await_probed()["auth"]["status"]
  end

  # A change announced by a read the setup started can arrive before this probe's; the
  # probe has finished once the agent offers its sign-in methods.
  defp await_probed do
    assert_receive {:hal_c2_providers_changed, _}, Wait.ms()
    entry = HalC2.Acp.entry("opencode")
    if entry["setup"]["canAuthenticate"], do: entry, else: await_probed()
  end

  test "an agent method signs in after the user opens its URL", %{auth_file: auth_file} do
    assert auth_status() == "unauthenticated"

    {:ok, %{"phase" => "starting", "flowId" => flow}} =
      HalC2.ProviderAuth.start(%{"instanceId" => "opencode", "methodId" => "browser"})

    interaction = await_phase("waiting")["interaction"]

    assert %{"type" => "browser", "id" => "e1", "url" => "https://example.com/login"} =
             interaction

    {:ok, _} =
      HalC2.ProviderAuth.respond(%{
        "instanceId" => "opencode",
        "flowId" => flow,
        "interactionId" => "e1",
        "response" => %{"type" => "browser", "action" => "accept"}
      })

    await_phase("succeeded")
    assert File.exists?(auth_file)
    assert auth_status() == "authenticated"
  end

  test "a terminal method runs the login command the user types into", %{auth_file: auth_file} do
    {:ok, %{"flowId" => flow}} =
      HalC2.ProviderAuth.start(%{"instanceId" => "opencode", "methodId" => "cli"})

    await_output("Paste code")

    {:ok, _} =
      HalC2.ProviderAuth.respond(%{
        "instanceId" => "opencode",
        "flowId" => flow,
        "interactionId" => "terminal",
        "response" => %{"type" => "terminal", "data" => "ok\n"}
      })

    await_phase("succeeded")
    assert File.exists?(auth_file)
  end

  test "a declined URL fails the sign-in; a cancelled one stops it" do
    {:ok, %{"flowId" => flow}} =
      HalC2.ProviderAuth.start(%{"instanceId" => "opencode", "methodId" => "browser"})

    await_phase("waiting")

    {:ok, _} =
      HalC2.ProviderAuth.respond(%{
        "instanceId" => "opencode",
        "flowId" => flow,
        "interactionId" => "e1",
        "response" => %{"type" => "browser", "action" => "decline"}
      })

    # The agent's own reason follows the MC's message (upstream #30295).
    assert await_phase("failed")["message"] ==
             "The ACP agent could not complete sign-in. declined."

    {:ok, %{"flowId" => flow}} =
      HalC2.ProviderAuth.start(%{"instanceId" => "opencode", "methodId" => "cli"})

    await_output("Paste code")

    assert {:ok, %{"phase" => "cancelled"}} =
             HalC2.ProviderAuth.cancel(%{"instanceId" => "opencode", "flowId" => flow})
  end

  test "instances of one agent sign in and out one at a time" do
    {settings, version} = HalC2.Settings.get()
    work = settings["providerInstances"]["opencode"]
    {:ok, _} = HalC2.Settings.put(put_in(settings["providerInstances"]["work"], work), version)

    commands = Application.get_env(:hal_c2, :acp_commands)
    Application.put_env(:hal_c2, :acp_commands, Map.put(commands, "work", commands["opencode"]))
    on_exit(fn -> HalC2.Acp.forget("work") end)

    shared =
      "Another provider instance is changing this shared sign-in. Finish or cancel it first."

    {:ok, %{"flowId" => flow}} =
      HalC2.ProviderAuth.start(%{"instanceId" => "opencode", "methodId" => "browser"})

    await_phase("waiting")
    work = %{"instanceId" => "work", "methodId" => "browser"}
    assert {:error, %{"detail" => ^shared}} = HalC2.ProviderAuth.start(work)
    assert {:error, %{"detail" => ^shared}} = HalC2.ProviderAuth.logout(work)

    # Cursor keeps a login of its own.
    cursor = %{"instanceId" => "cursor", "methodId" => "browser"}
    assert {:ok, %{"flowId" => other}} = HalC2.ProviderAuth.start(cursor)

    {:ok, _} = HalC2.ProviderAuth.cancel(%{"instanceId" => "cursor", "flowId" => other})
    {:ok, _} = HalC2.ProviderAuth.cancel(%{"instanceId" => "opencode", "flowId" => flow})
    assert {:ok, %{"phase" => "starting"}} = HalC2.ProviderAuth.start(work)
  end

  # The login one instance changed is the others' too: what they showed of it no longer holds.
  test "a sign-in tells the instances that share its login, and only those" do
    {settings, version} = HalC2.Settings.get()
    work = settings["providerInstances"]["opencode"]
    {:ok, _} = HalC2.Settings.put(put_in(settings["providerInstances"]["work"], work), version)

    commands = Application.get_env(:hal_c2, :acp_commands)
    Application.put_env(:hal_c2, :acp_commands, Map.put(commands, "work", commands["opencode"]))
    on_exit(fn -> HalC2.Acp.forget("work") end)

    for id <- ["work", "cursor"] do
      {:ok, _} = HalC2.ProviderAuth.subscribe(id, self())
      assert_receive {:hal_c2_provider_auth, ^id, %{"methods" => [_ | _]}}, Wait.ms()
    end

    {:ok, %{"flowId" => flow}} =
      HalC2.ProviderAuth.start(%{"instanceId" => "opencode", "methodId" => "browser"})

    waiting = await_phase("waiting")

    {:ok, _} =
      HalC2.ProviderAuth.respond(%{
        "instanceId" => "opencode",
        "flowId" => flow,
        "interactionId" => waiting["interaction"]["id"],
        "response" => %{"type" => "browser", "action" => "accept"}
      })

    # Told in either order, so each is waited for by its own instance.
    assert_receive {:hal_c2_provider_auth, "opencode", %{"phase" => "succeeded"}}, Wait.ms()
    changed = "This provider's shared sign-in changed."

    assert_receive {:hal_c2_provider_auth, "work",
                    %{"phase" => "idle", "message" => ^changed, "methods" => [_ | _]}},
                   Wait.ms()

    refute_received {:hal_c2_provider_auth, "cursor", _}
    refute_received {:hal_c2_provider_auth, "opencode", %{"message" => ^changed}}
  end

  defmodule Stub do
    @moduledoc false
    # Stands in for `HalC2.Acp.Auth`: an agent that gave no methods, whose sign-in says
    # which one it was asked for and goes on as `:provider_auth_stub`, the test, says.
    import ExUnit.Assertions

    def methods(_instance), do: {:error, "no methods"}
    def login_key(instance), do: {"stub", instance}

    def login(_instance, method, server, flow) do
      send(Application.get_env(:hal_c2, :provider_auth_stub), {:login, self(), method})
      terminal = %{"type" => "terminal", "id" => "t", "output" => "", "outputOffset" => 0}
      send(server, {:auth_interaction, flow, terminal, self()})
      assert_receive :closed, Wait.ms()
      send(server, {:auth_verifying, flow})
      assert_receive :done, Wait.ms()
      :ok
    end
  end

  test "a terminal that closed says so to its own client alone; without a list the agent picks" do
    for {key, value} <- [provider_auth_module: Stub, provider_auth_stub: self()] do
      Application.put_env(:hal_c2, key, value)
      on_exit(fn -> Application.delete_env(:hal_c2, key) end)
    end

    {:ok, _} = HalC2.ProviderAuth.subscribe("cursor", self())
    {:ok, %{"flowId" => flow}} = HalC2.ProviderAuth.start(%{"instanceId" => "cursor"}, "mine")
    assert_receive {:login, worker, nil}, Wait.ms()

    typed = fn owner ->
      input = %{
        "instanceId" => "cursor",
        "flowId" => flow,
        "interactionId" => "t",
        "response" => %{"type" => "terminal", "data" => "x"}
      }

      with {:error, %{"detail" => detail}} <- HalC2.ProviderAuth.respond(input, owner), do: detail
    end

    closed = "The provider sign-in terminal is no longer available."
    not_active = "This sign-in is no longer active in this client."

    await_phase("waiting")
    assert {:ok, _} = typed.("mine")

    for {step, phase} <- [closed: "verifying", done: "succeeded"] do
      send(worker, step)
      await_phase(phase)
      assert typed.("mine") == closed
      assert typed.("theirs") == not_active
    end
  end

  defmodule AntigravityStub do
    @moduledoc false
    # Stands in for `HalC2.Acp.Antigravity.Auth`: the test reports what its worker would.
    def methods(_instance) do
      ids = ~w(oauth-personal gemini-api-key agent-platform)
      {:ok, for(id <- ids, do: %{"id" => id, "name" => id})}
    end

    def login(_instance, _method, _server, _flow), do: Process.sleep(:infinity)
    def logout(_instance, _session), do: :ok
    def login_key(_instance), do: nil
    def authorization(_url), do: {:ok, %{}}
    def validate_callback(_pending, url), do: {:ok, url}
    def forward_callback(_uri), do: :ok
  end

  # Review of #4466: an API key's connection that ran out of time named Google, as did one
  # whose instance was switched away or that was sent a redirect URL.
  describe "what an Antigravity sign-in calls itself at each step" do
    setup do
      HalC2.Test.Env.put_app(:provider_auth_module, AntigravityStub)
      :ok
    end

    defp configure(fields) do
      {settings, version} = HalC2.Settings.get()
      entry = Map.merge(%{"driver" => "antigravity", "enabled" => true}, fields)

      {:ok, _} =
        HalC2.Settings.put(put_in(settings, ["providerInstances", "work"], entry), version)
    end

    defp flow do
      {:ok, %{"flowId" => id}} = HalC2.ProviderAuth.start(%{"instanceId" => "work"})
      id
    end

    defp work,
      do: :sys.get_state(elem(hd(Registry.lookup(HalC2.ProviderAuth.Registry, "work")), 0))

    # The phase and words after each of `events`, which a worker or a timer would send.
    defp said(events) do
      id = flow()
      [{server, _}] = Registry.lookup(HalC2.ProviderAuth.Registry, "work")
      link = %{"type" => "browser", "id" => id, "url" => "https://accounts.google.com/x"}

      steps =
        for event <- events do
          case event do
            {:hint, hint} ->
              send(server, {:hint, id, hint})

            :link ->
              send(server, {:auth_interaction, id, link, self()})

            :cancel ->
              {:ok, _} = HalC2.ProviderAuth.cancel(%{"instanceId" => "work", "flowId" => id})

            :logout ->
              {:ok, _} = HalC2.ProviderAuth.logout(%{"instanceId" => "work"})

            :switch ->
              configure(%{"driver" => "opencode"})

            other ->
              send(server, {other, id})
          end

          {work().auth["phase"], work().auth["message"]}
        end

      if work().flow, do: HalC2.ProviderAuth.cancel(%{"instanceId" => "work", "flowId" => id})
      steps
    end

    defp pasted(id) do
      input = %{"instanceId" => "work", "flowId" => id, "callbackUrl" => "http://127.0.0.1/x"}

      case HalC2.ProviderAuth.complete(input) do
        {:ok, %{"message" => message}} -> {:ok, message}
        {:error, %{"detail" => detail}} -> {:error, detail}
      end
    end

    test "is a connection for an API key, whatever the settings say meanwhile" do
      for method <- ["gemini-api-key", "agent-platform"] do
        key = %{"config" => %{"authMethod" => method, "apiKey" => "made-up"}}
        configure(key)
        {:ok, _} = HalC2.ProviderAuth.subscribe("work", self())
        too_long = {"failed", "Connecting to Antigravity took too long. Connect again."}
        checking = {"starting", "Checking credentials."}

        assert [
                 {"starting", "Antigravity has not started" <> _},
                 _,
                 ^checking,
                 verifying,
                 ^too_long
               ] =
                 said([
                   {:hint, :not_started},
                   :auth_started,
                   {:hint, :unreached},
                   :auth_verifying,
                   :expire
                 ])

        assert verifying == {"verifying", "Checking Antigravity access and models."}
        assert List.last(said([:auth_started, :expire])) == too_long
        assert [{"failed", "Antigravity did not respond" <> _}] = said([:expire])
        assert said([:cancel]) == [{"cancelled", "Connecting to Antigravity was cancelled."}]
        assert said([:logout]) == [{"idle", "Signed out of Antigravity."}]

        assert pasted(flow()) == {:error, "This connection takes no redirect URL."}
        HalC2.ProviderAuth.logout(%{"instanceId" => "work"})

        assert said([:switch]) == [
                 {"cancelled", "Connecting was cancelled: its settings changed."}
               ]
      end
    end

    test "is a Google sign-in for a Google account" do
      configure(%{"config" => %{"authMethod" => "oauth-personal"}})
      {:ok, _} = HalC2.ProviderAuth.subscribe("work", self())

      assert [
               _,
               {"starting", "Antigravity has not reached Google" <> _},
               {"waiting", waiting},
               _,
               over
             ] =
               said([:auth_started, {:hint, :unreached}, :link, :auth_verifying, :expire])

      assert waiting =~ "Open the Google sign-in link."
      assert over == {"failed", "Google sign-in expired. Start sign-in again."}

      assert [_, {"failed", "Antigravity could not reach Google." <> _}] =
               said([:auth_started, :expire])

      assert said([:cancel]) == [{"cancelled", "Google sign-in was cancelled."}]

      id = flow()
      assert {:error, "Wait for the Google sign-in link" <> _} = pasted(id)
      [{server, _}] = Registry.lookup(HalC2.ProviderAuth.Registry, "work")

      send(
        server,
        {:auth_interaction, id, %{"type" => "browser", "id" => id, "url" => "u"}, self()}
      )

      assert pasted(id) == {:ok, "Waiting for Google to finish sign-in."}
      assert {:error, "The sign-in response was already sent." <> _} = pasted(id)

      HalC2.ProviderAuth.logout(%{"instanceId" => "work"})
      assert [{"cancelled", "Google sign-in was cancelled: " <> _}] = said([:switch])
    end
  end

  # Review of #1284: Cursor's own words skipped the redaction, the sign-in-secret
  # suppression and the length limit every other agent's reason gets.
  describe "Cursor's sign-in failure" do
    defp cursor_declines(auth_file, reason) do
      File.write!(auth_file <> ".decline", reason)
      {:ok, _} = HalC2.ProviderAuth.subscribe("cursor", self())
      assert_receive {:hal_c2_provider_auth, "cursor", %{"methods" => _}}, Wait.ms()

      {:ok, %{"flowId" => flow}} =
        HalC2.ProviderAuth.start(%{"instanceId" => "cursor", "methodId" => "browser"})

      await_phase("waiting")

      {:ok, _} =
        HalC2.ProviderAuth.respond(%{
          "instanceId" => "cursor",
          "flowId" => flow,
          "interactionId" => "e1",
          "response" => %{"type" => "browser", "action" => "decline"}
        })

      state = await_failed()
      HalC2.Acp.forget("cursor")
      state["message"]
    end

    defp await_failed do
      receive do
        {:hal_c2_provider_auth, _, %{"phase" => "failed"} = state} -> state
        {:hal_c2_provider_auth, _, _} -> await_failed()
      after
        Wait.ms() -> flunk("no failed state")
      end
    end

    test "keeps its own wording, cut to the length limit", %{auth_file: auth_file} do
      text = "A paid Cursor plan is needed. " <> String.duplicate("x", 800)
      message = cursor_declines(auth_file, text)
      assert message =~ "A paid Cursor plan is needed."
      assert String.length(message) <= 500
    end

    test "leaves out a sign-in address or device code", %{auth_file: auth_file} do
      message = cursor_declines(auth_file, "Open https://cursor.com/loginDeepControl?code=1 now")
      assert message == "The ACP agent could not complete sign-in."
    end

    test "redacts credentials", %{auth_file: auth_file} do
      message =
        cursor_declines(auth_file, "Rejected: Authorization: Bearer abcdefghijklmnop1234567890")

      refute message =~ "abcdefghijklmnop1234567890"
    end
  end

  defp flush_provider_changes do
    receive do
      {:hal_c2_providers_changed, _} -> flush_provider_changes()
    after
      0 -> :ok
    end
  end

  defp await_phase(phase) do
    receive do
      {:hal_c2_provider_auth, _, %{"phase" => ^phase} = state} ->
        state

      {:hal_c2_provider_auth, _, %{"phase" => "failed"} = state} ->
        flunk("failed: #{state["message"]}")

      {:hal_c2_provider_auth, _, _} ->
        await_phase(phase)
    after
      Wait.ms() -> flunk("no #{phase} state")
    end
  end

  defp await_output(text) do
    receive do
      {:hal_c2_provider_auth, _, %{"interaction" => %{"type" => "terminal", "output" => output}}} ->
        if output =~ text, do: :ok, else: await_output(text)

      {:hal_c2_provider_auth, _, _} ->
        await_output(text)
    after
      Wait.ms() -> flunk("no terminal output #{inspect(text)}")
    end
  end
end

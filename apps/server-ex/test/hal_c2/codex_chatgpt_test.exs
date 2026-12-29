defmodule HalC2.Codex.ChatGptTest do
  # The checks around a ChatGPT sign-in run through HAL-C2: which link is OpenAI's,
  # which pasted address is the sign-in's callback, and which instance is managed.
  use ExUnit.Case, async: false

  alias HalC2.Codex.ChatGpt
  alias HalC2.Settings

  @moduletag :tmp_dir

  @link "https://auth.openai.com/oauth/authorize?response_type=code&client_id=app_x" <>
          "&redirect_uri=http%3A%2F%2Flocalhost%3A1455%2Fauth%2Fcallback&state=s1"

  setup %{tmp_dir: dir} do
    previous = Application.get_env(:hal_c2, :home)
    Application.put_env(:hal_c2, :home, dir)

    on_exit(fn ->
      if previous == nil,
        do: Application.delete_env(:hal_c2, :home),
        else: Application.put_env(:hal_c2, :home, previous)
    end)

    start_supervised!(Settings)
    :ok
  end

  describe "authorization/1" do
    test "reads the loopback callback and state of OpenAI's link" do
      assert {:ok, %{redirect_uri: "http://localhost:1455/auth/callback", state: "s1"}} =
               ChatGpt.authorization(@link)
    end

    test "refuses a link that is not OpenAI's sign-in page or names no loopback callback" do
      for link <- [
            String.replace(@link, "auth.openai.com", "auth.openai.com.example.org"),
            String.replace(@link, "https://", "http://"),
            String.replace(@link, "/oauth/authorize", "/oauth/other"),
            String.replace(@link, "&state=s1", ""),
            String.replace(@link, "localhost", "example.org"),
            nil
          ] do
        assert ChatGpt.authorization(link) == :error, inspect(link)
      end
    end
  end

  describe "validate_callback/2" do
    setup do
      {:ok, pending} = ChatGpt.authorization(@link)
      %{pending: pending}
    end

    test "delivers the callback with the sign-in's state", %{pending: pending} do
      for pasted <- [
            "http://localhost:1455/auth/callback?code=c1&state=s1",
            "  localhost:1455/auth/callback?code=c1&state=s1\n",
            "http://127.0.0.1:1455/auth/callback?code=c1&state=s1",
            "http://localhost:1455/auth/callback?error=access_denied&state=s1"
          ] do
        assert {:ok, %URI{host: "localhost", port: 1455, path: "/auth/callback", query: query}} =
                 ChatGpt.validate_callback(pending, pasted),
               inspect(pasted)

        assert %{"state" => "s1"} = URI.decode_query(query)
      end
    end

    test "refuses an address that points anywhere but the callback", %{pending: pending} do
      for pasted <- [
            "https://localhost:1455/auth/callback?code=c1",
            "http://example.org:1455/auth/callback?code=c1",
            "http://localhost:1456/auth/callback?code=c1",
            "http://localhost:1455/other?code=c1",
            "http://user@localhost:1455/auth/callback?code=c1",
            "http://localhost:1455/auth/callback?code=c1#x",
            ""
          ] do
        assert {:error, "This address is not the ChatGPT sign-in callback."} =
                 ChatGpt.validate_callback(pending, pasted),
               inspect(pasted)
      end
    end

    test "refuses an address without this sign-in's one state", %{pending: pending} do
      callback = "http://localhost:1455/auth/callback?"

      for query <- [
            "code=c1",
            "error=access_denied",
            "code=c1&state=",
            "code=c1&state=s1&state=s1",
            "code=c1&state=s1&state=s2"
          ] do
        assert {:error, "This is not the whole callback address." <> _ = detail} =
                 ChatGpt.validate_callback(pending, callback <> query),
               query

        assert detail =~ "Copy the whole address"
        refute detail =~ "c1"
      end

      # The last one was cut or mangled on the way.
      for state <- ["s2", "s1%"] do
        assert {:error, "This callback address belongs to another ChatGPT sign-in." <> _ = detail} =
                 ChatGpt.validate_callback(pending, callback <> "code=c1&state=" <> state),
               state

        assert detail =~ "Copy the whole address"
      end
    end

    test "refuses a missing or doubled answer and a huge address", %{pending: pending} do
      callback = "http://localhost:1455/auth/callback?"

      for query <- [
            "state=s1",
            "code=&state=s1",
            "code=c1&error=x&state=s1",
            "code=c1&code=c2&state=s1"
          ] do
        assert {:error, "The callback address must carry one ChatGPT sign-in answer."} =
                 ChatGpt.validate_callback(pending, callback <> query),
               query
      end

      assert {:error, "The callback address is too long."} =
               ChatGpt.validate_callback(
                 pending,
                 callback <> "code=" <> String.duplicate("c", 17_000)
               )
    end
  end

  describe "login/4" do
    # A Codex that answers the sign-in's start with OpenAI's link and then exits.
    @dies_after_start """
    import json, sys
    LINK = sys.argv[1]
    for line in sys.stdin:
        msg = json.loads(line)
        if msg.get("method") == "initialize":
            print(json.dumps({"id": msg["id"], "result": {}}), flush=True)
        elif msg.get("method") == "account/login/start":
            result = {"type": "chatgpt", "loginId": "l1", "authUrl": LINK}
            print(json.dumps({"id": msg["id"], "result": result}), flush=True)
            sys.exit(0)
    """

    test "fails at once when Codex stops before the sign-in completes", %{tmp_dir: dir} do
      script = Path.join(dir, "codex.py")
      File.write!(script, @dies_after_start)
      HalC2.Test.Env.put_app(:codex_command, ["python3", script, @link])

      server = self()
      {pid, ref} = spawn_monitor(fn -> ChatGpt.login("codex", "chatgpt", server, "f1") end)

      assert_receive {:auth_interaction, "f1", %{"url" => @link}, ^pid}, 15_000

      assert_receive {:DOWN, ^ref, :process, ^pid,
                      {:shutdown,
                       {:failed,
                        "Codex stopped before the ChatGPT sign-in finished. Start sign-in again."}}},
                     15_000
    end
  end

  # #3491: a sign-in whose instance switched to the Codex CLI's login finished under
  # the old mode, kept the account and said it succeeded.
  describe "a ChatGPT sign-in its Codex switched away from, or that is cancelled" do
    # Codex is stopped with its sign-in, which logs its connection's end.
    @describetag capture_log: true
    @fake_codex Path.expand("../support/fake_codex.py", __DIR__)

    setup %{tmp_dir: dir} do
      {:ok, _} = Application.ensure_all_started(:inets)
      {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
      {:ok, port} = :inet.port(socket)
      :gen_tcp.close(socket)
      HalC2.Test.Env.put_system("FAKE_CODEX_CHATGPT", "1")
      HalC2.Test.Env.put_system("FAKE_CODEX_LOGIN_PORT", Integer.to_string(port))
      HalC2.Test.Env.put_app(:codex_command, ["python3", @fake_codex])
      start_supervised!({Registry, keys: :unique, name: HalC2.ProviderAuth.Registry})

      start_supervised!(
        {DynamicSupervisor, name: HalC2.ProviderAuth.Supervisor, strategy: :one_for_one}
      )

      shared = Path.join(dir, "codex")
      File.mkdir_p!(shared)
      set_mode(%{"homePath" => shared, "setupMode" => "managed"})
      %{port: port}
    end

    test "saves no account and does not succeed", %{port: port} do
      {:ok, _} = HalC2.ProviderAuth.subscribe("codex", self())
      {:ok, %{"flowId" => flow}} = HalC2.ProviderAuth.start(%{"instanceId" => "codex"})
      %{"interaction" => %{"url" => url}} = await_phase(flow, "waiting")
      {:ok, %{state: state}} = ChatGpt.authorization(url)

      # The sign-in finishes before the MC hears of the switch: its worker is done
      # and the switch is saved while the sign-in's process is held.
      [{server, _}] = Registry.lookup(HalC2.ProviderAuth.Registry, "codex")
      worker = :sys.get_state(server).flow.worker
      ref = Process.monitor(worker)
      :ok = :sys.suspend(server)
      callback = ~c"http://127.0.0.1:#{port}/auth/callback?code=c1&state=#{state}"
      {:ok, {{_, 200, _}, _, _}} = :httpc.request(:get, {callback, []}, [timeout: 10_000], [])
      assert_receive {:DOWN, ^ref, :process, ^worker, _reason}, 15_000
      set_mode(%{"setupMode" => "existing"})
      :ok = :sys.resume(server)

      assert %{"message" => message} = await_phase(flow, "cancelled")
      assert message =~ "no longer signs in through HAL-C2"
      refute_received {:hal_c2_provider_auth, "codex", %{"phase" => "succeeded"}}
      assert ChatGpt.record("codex") == nil
      refute File.exists?(Path.join(ChatGpt.home("codex"), "auth.json"))
    end

    test "is cancelled by the switch while it waits on OpenAI" do
      {:ok, _} = HalC2.ProviderAuth.subscribe("codex", self())
      {:ok, %{"flowId" => flow}} = HalC2.ProviderAuth.start(%{"instanceId" => "codex"})
      await_phase(flow, "waiting")
      [{server, _}] = Registry.lookup(HalC2.ProviderAuth.Registry, "codex")
      ref = Process.monitor(:sys.get_state(server).flow.worker)

      set_mode(%{"setupMode" => "existing"})

      await_phase(flow, "cancelled")
      assert_receive {:DOWN, ^ref, :process, _, :killed}, 5_000
      assert ChatGpt.record("codex") == nil
    end

    test "the idle state names the login source the instance switched to" do
      {:ok, auth} = HalC2.ProviderAuth.subscribe("codex", self())
      # The methods are read off the process, and may be in before the subscriber.
      unless auth["methods"], do: await_idle("hal-c2", [%{"id" => "chatgpt"}])
      assert auth["credentialOwner"] == "hal-c2"

      set_mode(%{"setupMode" => "existing"})
      await_idle("provider", [])

      set_mode(%{"setupMode" => "managed"})
      await_idle("hal-c2", [%{"id" => "chatgpt"}])
    end

    # A release upgrade (`HalC2.Upgrade.Appup`) keeps the process, which migrates
    # its state through `code_change/3`.
    test "a sign-in open across a release upgrade is still cancelled by the switch" do
      {:ok, _} = HalC2.ProviderAuth.subscribe("codex", self())
      {:ok, %{"flowId" => flow}} = HalC2.ProviderAuth.start(%{"instanceId" => "codex"})
      await_phase(flow, "waiting")
      [{server, _}] = Registry.lookup(HalC2.ProviderAuth.Registry, "codex")
      ref = Process.monitor(:sys.get_state(server).flow.worker)

      # The state of a process from before flows kept their kind: it watches no
      # settings, and neither it nor its flow knows its kind.
      :ok = :sys.suspend(server)
      Settings.unwatch(server)

      :sys.replace_state(server, fn state ->
        state
        |> Map.drop([:kind, :leaving])
        |> Map.update!(:flow, &Map.drop(&1, [:kind, :in_place?]))
      end)

      :ok = :sys.change_code(server, HalC2.ProviderAuth, :old, [])
      :ok = :sys.resume(server)
      # The process watches settings again once it has handled what it sent itself.
      _ = :sys.get_state(server)

      set_mode(%{"setupMode" => "existing"})

      assert %{"message" => message} = await_phase(flow, "cancelled")
      assert message =~ "no longer signs in through HAL-C2"
      assert_receive {:DOWN, ^ref, :process, _, :killed}, 5_000
      await_idle("provider", [])
      assert Process.alive?(server)
    end

    # #3533: Codex writes the login before it reports the sign-in complete, so the
    # switch finds it written. #3562: a login the instance had is not touched meanwhile.
    for signed_in? <- [false, true] do
      had = if signed_in?, do: "a login", else: "no login"

      test "a switch while the sign-in verifies leaves an instance with #{had} as it was",
           %{port: port} do
        HalC2.Test.Env.put_system("FAKE_CODEX_ACCOUNT_READ_HANG", "1")
        had = if unquote(signed_in?), do: had_login()
        record = ChatGpt.record("codex")
        {:ok, _} = HalC2.ProviderAuth.subscribe("codex", self())
        {:ok, %{"flowId" => flow}} = HalC2.ProviderAuth.start(%{"instanceId" => "codex"})
        %{"interaction" => %{"url" => url}} = await_phase(flow, "waiting")
        sign_in(url, port)
        await_phase(flow, "verifying")
        # Codex wrote the login in the sign-in's own home, owner-only as the instance's.
        assert [home] = sign_in_homes()
        assert File.exists?(Path.join(home, "auth.json"))
        assert Bitwise.band(File.stat!(home).mode, 0o777) == 0o700
        assert login() == had

        set_mode(%{"setupMode" => "existing"})

        await_phase(flow, "cancelled")
        assert login() == had
        assert sign_in_homes() == []
        assert ChatGpt.record("codex") == record
      end
    end

    test "a switch heard before the sign-in's end drops its login", %{port: port} do
      had = had_login()
      {:ok, _} = HalC2.ProviderAuth.subscribe("codex", self())
      {:ok, %{"flowId" => flow}} = HalC2.ProviderAuth.start(%{"instanceId" => "codex"})
      %{"interaction" => %{"url" => url}} = await_phase(flow, "waiting")
      [{server, _}] = Registry.lookup(HalC2.ProviderAuth.Registry, "codex")
      worker = :sys.get_state(server).flow.worker
      ref = Process.monitor(worker)

      # The switch reaches the held process first, then the sign-in's end.
      :ok = :sys.suspend(server)
      set_mode(%{"setupMode" => "existing"})
      sign_in(url, port)
      assert_receive {:DOWN, ^ref, :process, ^worker, {:shutdown, {:signed_in, _}}}, 15_000
      :ok = :sys.resume(server)

      await_phase(flow, "cancelled")
      refute_received {:hal_c2_provider_auth, "codex", %{"phase" => "succeeded"}}
      assert login() == had
      assert sign_in_homes() == []
      assert %{"email" => "old@example.com", "signedIn" => true} = ChatGpt.record("codex")
    end

    test "a sign-in cancelled as it finishes keeps nothing of it", %{port: port} do
      had = had_login()
      {:ok, _} = HalC2.ProviderAuth.subscribe("codex", self())
      {:ok, %{"flowId" => flow}} = HalC2.ProviderAuth.start(%{"instanceId" => "codex"})
      %{"interaction" => %{"url" => url}} = await_phase(flow, "waiting")
      [{server, _}] = Registry.lookup(HalC2.ProviderAuth.Registry, "codex")
      worker = :sys.get_state(server).flow.worker
      ref = Process.monitor(worker)

      # The cancel reaches the held process first, then the sign-in's end.
      :ok = :sys.suspend(server)
      cancel = :gen_server.send_request(server, {:cancel, flow, nil})
      sign_in(url, port)
      assert_receive {:DOWN, ^ref, :process, ^worker, {:shutdown, {:signed_in, _}}}, 15_000
      :ok = :sys.resume(server)

      assert {:reply, {:ok, %{"phase" => "cancelled"}}} =
               :gen_server.receive_response(cancel, 5_000)

      assert login() == had
      assert sign_in_homes() == []
      assert %{"email" => "old@example.com", "signedIn" => true} = ChatGpt.record("codex")
    end

    # #3620: Codex, still stopping with its cancelled sign-in, writes the login OpenAI
    # approved at that moment. The cancel looked for one before Codex was gone, and it stayed.
    for signed_in? <- [false, true] do
      had = if signed_in?, do: "a login", else: "no login"

      test "a cancel waits for its Codex, whose last login an instance with #{had} never gets",
           %{port: port} do
        had = if unquote(signed_in?), do: had_login()
        record = ChatGpt.record("codex")
        {:ok, _} = HalC2.ProviderAuth.subscribe("codex", self())
        {:ok, %{"flowId" => flow}} = HalC2.ProviderAuth.start(%{"instanceId" => "codex"})
        %{"interaction" => %{"url" => url}} = await_phase(flow, "waiting")
        [{server, _}] = Registry.lookup(HalC2.ProviderAuth.Registry, "codex")
        worker = Process.monitor(:sys.get_state(server).flow.worker)
        # Held, the connection does not stop its Codex.
        program = program()
        true = :erlang.suspend_process(program)

        cancel = :gen_server.send_request(server, {:cancel, flow, nil})
        assert_receive {:DOWN, ^worker, :process, _, :killed}, 5_000
        sign_in(url, port)
        assert [home] = sign_in_homes()
        assert File.exists?(Path.join(home, "auth.json"))
        true = :erlang.resume_process(program)

        assert {:reply, {:ok, %{"phase" => "cancelled", "message" => message}}} =
                 :gen_server.receive_response(cancel, 15_000)

        refute Process.alive?(program)
        assert message == "ChatGPT sign-in was cancelled."
        assert login() == had
        assert sign_in_homes() == []
        assert ChatGpt.record("codex") == record
      end
    end

    # #3620: the login another Codex of the instance writes while the sign-in runs (a
    # thread's, refreshing its token) is not the sign-in's to undo.
    test "a cancel leaves the login written meanwhile by another Codex" do
      had_login()
      refreshed = ~s({"fake_account":{"email":"old@example.com"},"refreshed":true})
      {:ok, _} = HalC2.ProviderAuth.subscribe("codex", self())
      {:ok, %{"flowId" => flow}} = HalC2.ProviderAuth.start(%{"instanceId" => "codex"})
      await_phase(flow, "waiting")
      File.write!(login_file(), refreshed)

      {:ok, _} = HalC2.ProviderAuth.cancel(%{"instanceId" => "codex", "flowId" => flow})
      assert File.read!(login_file()) == refreshed
      assert %{"email" => "old@example.com", "signedIn" => true} = ChatGpt.record("codex")
    end

    # #3620: a Codex that does not stop in time can still write its login after the
    # cancel is answered.
    test "a login written after the cancel is answered is not the instance's", %{port: port} do
      HalC2.Test.Env.put_app(:provider_auth_stop_ms, 50)
      had = had_login()
      {:ok, _} = HalC2.ProviderAuth.subscribe("codex", self())
      {:ok, %{"flowId" => flow}} = HalC2.ProviderAuth.start(%{"instanceId" => "codex"})
      %{"interaction" => %{"url" => url}} = await_phase(flow, "waiting")
      # Held, the connection does not stop its Codex.
      program = program()
      true = :erlang.suspend_process(program)

      assert {:ok, %{"phase" => "cancelled", "message" => message}} =
               HalC2.ProviderAuth.cancel(%{"instanceId" => "codex", "flowId" => flow})

      assert message =~ "has not stopped yet"
      sign_in(url, port)
      assert login() == had

      # Once it has stopped, what it wrote goes too.
      [{server, _}] = Registry.lookup(HalC2.ProviderAuth.Registry, "codex")
      ref = Process.monitor(program)
      true = :erlang.resume_process(program)
      assert_receive {:DOWN, ^ref, :process, _, _}, 15_000
      assert :sys.get_state(server).leaving == %{}
      assert login() == had
      assert sign_in_homes() == []
    end

    test "a sign-in that is kept replaces the login the instance had", %{port: port} do
      had = had_login()
      {:ok, _} = HalC2.ProviderAuth.subscribe("codex", self())
      {:ok, %{"flowId" => flow}} = HalC2.ProviderAuth.start(%{"instanceId" => "codex"})
      %{"interaction" => %{"url" => url}} = await_phase(flow, "waiting")
      sign_in(url, port)
      await_phase(flow, "succeeded")
      assert login() not in [nil, had]
      assert Bitwise.band(File.stat!(login_file()).mode, 0o777) == 0o600
      assert sign_in_homes() == []
      assert %{"email" => "me@example.com", "signedIn" => true} = ChatGpt.record("codex")
    end

    # A sign-in the MC did not live to end leaves its home, with links into the shared one.
    test "a sign-in removes what an earlier one left, and nothing it links to", %{tmp_dir: dir} do
      left = ChatGpt.home("codex") <> ".left"
      File.mkdir_p!(left)
      File.write!(Path.join(left, "auth.json"), "{}")
      kept = Path.join(dir, "kept")
      File.mkdir_p!(kept)
      File.write!(Path.join(kept, "thread"), "kept")
      File.ln_s!(kept, Path.join(left, "sessions"))
      # Another instance's home, which only starts alike.
      other = ChatGpt.home("codex-work")

      {:ok, _} = HalC2.ProviderAuth.subscribe("codex", self())
      {:ok, %{"flowId" => flow}} = HalC2.ProviderAuth.start(%{"instanceId" => "codex"})
      await_phase(flow, "waiting")
      refute File.exists?(left)
      assert [_running] = sign_in_homes()
      assert File.read!(Path.join(kept, "thread")) == "kept"
      assert File.dir?(other)
    end

    # #3619: an account moved while a sign-in of its instance ran came back to the
    # source with the sign-in's cancel, which put back the login it had found.
    test "an account is not moved away while a sign-in of its instance runs" do
      had = had_login()
      # Another environment of the cluster: this node stands in for it.
      if :ets.whereis(HalC2.Shell.Mcs) == :undefined,
        do: :ets.new(HalC2.Shell.Mcs, [:named_table, :public])

      :ets.insert(HalC2.Shell.Mcs, {node(), %{"environmentId" => "env-other"}})
      {:ok, _} = HalC2.ProviderAuth.subscribe("codex", self())
      {:ok, %{"flowId" => flow}} = HalC2.ProviderAuth.start(%{"instanceId" => "codex"})
      await_phase(flow, "waiting")

      assert {:error, %{"detail" => detail}} =
               ChatGpt.move(%{"instanceId" => "codex", "environmentId" => "env-other"})

      assert detail =~ "A ChatGPT sign-in of this Codex is running here."

      {:ok, _} = HalC2.ProviderAuth.cancel(%{"instanceId" => "codex", "flowId" => flow})
      assert File.read!(login_file()) == had
      assert %{"email" => "old@example.com", "signedIn" => true} = ChatGpt.record("codex")
    end

    # #3619: a login moved here while a sign-in of the instance ran was taken, and the
    # sign-in's cancel then put back the login it had found, after the source let go.
    test "a login moved here while a sign-in runs is refused; one moved after it stays" do
      had = had_login()
      moved = ~s({"fake_account":{"email":"moved@example.com"}})
      {:ok, _} = HalC2.ProviderAuth.subscribe("codex", self())
      {:ok, %{"flowId" => flow}} = HalC2.ProviderAuth.start(%{"instanceId" => "codex"})
      await_phase(flow, "waiting")

      assert {:error, detail} = ChatGpt.adopt("codex", moved, %{"email" => "moved@example.com"})
      assert detail =~ "A ChatGPT sign-in of this Codex is running on that environment."

      {:ok, _} = HalC2.ProviderAuth.cancel(%{"instanceId" => "codex", "flowId" => flow})
      assert File.read!(login_file()) == had

      # Taken while no sign-in runs, it stays, through a later sign-in's cancel too.
      assert :ok = ChatGpt.adopt("codex", moved, %{"email" => "moved@example.com"})
      {:ok, %{"flowId" => flow}} = HalC2.ProviderAuth.start(%{"instanceId" => "codex"})
      await_phase(flow, "waiting")
      {:ok, _} = HalC2.ProviderAuth.cancel(%{"instanceId" => "codex", "flowId" => flow})
      assert File.read!(login_file()) == moved
      assert %{"email" => "moved@example.com", "signedIn" => true} = ChatGpt.record("codex")
    end

    test "a login moved here is refused where the policy says how Codex starts", %{tmp_dir: dir} do
      moved = ~s({"fake_account":{"email":"moved@example.com"}})
      set_mode(%{"setupMode" => "existing"})
      settings = HalC2.Settings.saved()
      pin = %{"codex" => %{"locked" => true, "binaryPath" => "/c"}}
      pinned = %{"providers" => %{"instances" => pin}}

      for limits <- [pinned, Map.put(pinned, "maxRuntimeMode", "auto")] do
        HalC2.Test.Policy.deploy(dir, HalC2.Test.Policy.document(%{}, %{"limits" => limits}))
        :ok = HalC2.ManagedPolicy.load()

        assert {:error, "Acme's policy on that environment does not allow" <> _} =
                 ChatGpt.adopt("codex", moved, %{"email" => "moved@example.com"})

        refute File.exists?(login_file())
        assert HalC2.Settings.saved() == settings
      end

      # A cap that pins nothing leaves HAL-C2's own Codex, which starts as HAL-C2 does it.
      capped = HalC2.Test.Policy.document(%{}, %{"limits" => %{"maxRuntimeMode" => "auto"}})
      HalC2.Test.Policy.deploy(dir, capped)
      :ok = HalC2.ManagedPolicy.load()
      assert :ok = ChatGpt.adopt("codex", moved, %{"email" => "moved@example.com"})
    end

    # The login was in place, but the environment it came from was told the move failed and
    # kept its own copy, when this one's limits were busy (a reset credit being used).
    test "a login moved here is reported as taken while the limits are busy" do
      start_supervised!(HalC2.ProviderUsageLimits)
      :ok = HalC2.ProviderUsageLimits.refresh([])
      Application.put_env(:hal_c2, :limits_refresh_wait_ms, 20)
      on_exit(fn -> Application.delete_env(:hal_c2, :limits_refresh_wait_ms) end)
      moved = ~s({"fake_account":{"email":"moved@example.com"}})

      :ok = :sys.suspend(HalC2.ProviderUsageLimits)
      assert :ok = ChatGpt.adopt("codex", moved, %{"email" => "moved@example.com"})
      :ok = :sys.resume(HalC2.ProviderUsageLimits)

      assert File.read!(login_file()) == moved
      assert %{"email" => "moved@example.com", "signedIn" => true} = ChatGpt.record("codex")
    end

    # #3619: a login that cannot be read is not the sign-in's to remove, nor to write over.
    test "a sign-in whose login cannot be put in place ends failed and changes nothing",
         %{port: port} do
      File.mkdir_p!(Path.join(login_file(), "in-the-way"))
      remember_old_account()
      {:ok, _} = HalC2.ProviderAuth.subscribe("codex", self())
      {:ok, %{"flowId" => flow}} = HalC2.ProviderAuth.start(%{"instanceId" => "codex"})
      %{"interaction" => %{"url" => url}} = await_phase(flow, "waiting")
      sign_in(url, port)

      message = await_phase(flow, "failed")["message"]
      assert message =~ "HAL-C2 could not save the ChatGPT login"
      assert message =~ "This Codex keeps the account it had."
      refute HalC2.ProviderAuth.signing_in?("codex")
      assert File.dir?(Path.join(login_file(), "in-the-way"))
      assert sign_in_homes() == []
      assert %{"email" => "old@example.com", "signedIn" => true} = ChatGpt.record("codex")
    end

    # #3619: each write of the login stages its own file, so another write's staging
    # cannot swap the bytes it puts in place.
    test "a login write stages its own file" do
      File.mkdir_p!(login_file() <> ".writing")
      moved = ~s({"fake_account":{"email":"moved@example.com"}})
      assert :ok = ChatGpt.adopt("codex", moved, %{"email" => "moved@example.com"})
      assert File.read!(login_file()) == moved
      assert Bitwise.band(File.stat!(login_file()).mode, 0o777) == 0o600
    end

    # #3540: a sign-in worker running `login/4` from before #3533 saved its account
    # itself and exited `:normal`, or `{:shutdown, {:succeeded, message}}`. New code
    # never ends that way, so the old worker is faked inside the sign-in's process.
    for {reason, message} <- [
          {:normal, "Signed in with ChatGPT."},
          {{:shutdown, {:succeeded, "Welcome back."}}, "Welcome back."}
        ] do
      test "an old sign-in worker that exits #{inspect(reason)} succeeds with its account" do
        {_server, worker, flow} = old_worker()

        send(worker, {:exit, unquote(Macro.escape(reason))})

        assert await_phase(flow, "succeeded")["message"] == unquote(message)
        assert File.exists?(login_file())
        assert %{"email" => "me@example.com", "signedIn" => true} = ChatGpt.record("codex")
      end

      test "an old sign-in worker that exits #{inspect(reason)} after a switch keeps nothing" do
        {server, worker, flow} = old_worker()
        ref = Process.monitor(worker)

        # The worker ends, and then the switch is saved, before the sign-in's process
        # hears of either.
        :ok = :sys.suspend(server)
        send(worker, {:exit, unquote(Macro.escape(reason))})
        assert_receive {:DOWN, ^ref, :process, ^worker, _}, 5_000
        set_mode(%{"setupMode" => "existing"})
        :ok = :sys.resume(server)

        assert await_phase(flow, "cancelled")["message"] =~ "no longer signs in through HAL-C2"
        refute_received {:hal_c2_provider_auth, "codex", %{"phase" => "succeeded"}}
        refute File.exists?(login_file())
        assert %{"email" => "me@example.com", "signedIn" => false} = ChatGpt.record("codex")
      end
    end

    # #3620: a sign-in from before the upgrade ran in the instance's own home, where its
    # login cannot be told from one a session refreshed: it stays, and the user is told.
    test "a cancelled sign-in from before an upgrade keeps a login it finds, and says so" do
      had = had_login()
      {_server, _worker, flow} = old_worker()

      assert {:ok, %{"phase" => "cancelled", "message" => message}} =
               HalC2.ProviderAuth.cancel(%{"instanceId" => "codex", "flowId" => flow})

      assert message =~ "ChatGPT sign-in was cancelled. It started before HAL-C2 was updated"
      assert login() == had
      assert %{"email" => "old@example.com", "signedIn" => true} = ChatGpt.record("codex")
    end

    # A sign-in carried across a release upgrade, its worker replaced by one running
    # the old `login/4`: on `{:exit, reason}` it writes the login and remembers the
    # account, as Codex and the old worker did, and exits `reason`.
    defp old_worker do
      {:ok, _} = HalC2.ProviderAuth.subscribe("codex", self())
      {:ok, %{"flowId" => flow}} = HalC2.ProviderAuth.start(%{"instanceId" => "codex"})
      await_phase(flow, "waiting")
      [{server, _}] = Registry.lookup(HalC2.ProviderAuth.Registry, "codex")
      login = login_file()
      :ok = :sys.suspend(server)
      Settings.unwatch(server)

      # Runs in the sign-in's process, so the fake is linked to it as its worker was.
      :sys.replace_state(server, fn state ->
        Process.unlink(state.flow.worker)
        Process.exit(state.flow.worker, :kill)

        fake =
          spawn_link(fn ->
            receive do
              {:exit, reason} ->
                File.write!(login, ~s({"fake_account":{"email":"me@example.com"}}))
                ChatGpt.seen("codex", %{"type" => "chatgpt", "email" => "me@example.com"})
                exit(reason)
            after
              # Told to exit, or killed by the sign-in, well before this.
              60_000 -> exit(:not_told)
            end
          end)

        flow = state.flow |> Map.drop([:kind, :in_place?]) |> Map.put(:worker, fake)
        %{Map.drop(state, [:kind, :leaving]) | flow: flow}
      end)

      :ok = :sys.change_code(server, HalC2.ProviderAuth, :old, [])
      :ok = :sys.resume(server)
      %{flow: %{worker: fake}} = :sys.get_state(server)
      {server, fake, flow}
    end

    defp remember_old_account,
      do: ChatGpt.seen("codex", %{"type" => "chatgpt", "email" => "old@example.com"})

    # The instance is signed in with the old account; its login's contents.
    defp had_login do
      File.write!(login_file(), ~s({"fake_account":{"email":"old@example.com"}}))
      File.chmod!(login_file(), 0o600)
      remember_old_account()
      File.read!(login_file())
    end

    # The connection of the running sign-in's Codex, linked to its worker.
    defp program do
      [{server, _}] = Registry.lookup(HalC2.ProviderAuth.Registry, "codex")
      {:links, links} = Process.info(:sys.get_state(server).flow.worker, :links)
      [program] = Enum.filter(links, &(is_pid(&1) and &1 != server))
      program
    end

    defp login_file, do: Path.join(ChatGpt.home("codex"), "auth.json")

    # The login the instance has, or nil.
    defp login do
      case File.read(login_file()) do
        {:ok, login} -> login
        {:error, :enoent} -> nil
      end
    end

    # The homes sign-ins of the instance run in, or left.
    defp sign_in_homes, do: Path.wildcard(ChatGpt.home("codex") <> ".*")

    # Answers the sign-in as OpenAI's page would, on Codex's login listener.
    defp sign_in(url, port) do
      {:ok, %{state: state}} = ChatGpt.authorization(url)
      callback = ~c"http://127.0.0.1:#{port}/auth/callback?code=c1&state=#{state}"
      {:ok, {{_, 200, _}, _, _}} = :httpc.request(:get, {callback, []}, [timeout: 10_000], [])
    end

    defp set_mode(config) do
      {:ok, _} =
        Settings.update(fn settings ->
          Map.update(settings, "providers", %{"codex" => config}, fn providers ->
            Map.update(providers, "codex", config, &Map.merge(&1, config))
          end)
        end)
    end

    defp await_idle(owner, methods) do
      assert_receive {:hal_c2_provider_auth, "codex",
                      %{"credentialOwner" => ^owner, "methods" => listed}},
                     15_000

      if Enum.map(listed, &Map.take(&1, ["id"])) != methods, do: await_idle(owner, methods)
    end

    defp await_phase(flow, phase) do
      assert_receive {:hal_c2_provider_auth, "codex",
                      %{"flowId" => ^flow, "phase" => ^phase} = auth},
                     15_000

      auth
    end
  end

  describe "managed?/1" do
    test "is each instance's own mode, never the built-in instance's" do
      {:ok, _} =
        Settings.put(
          %{
            "providers" => %{"codex" => %{"setupMode" => "managed"}},
            "providerInstances" => %{
              "codex-work" => %{"driver" => "codex"},
              "codex-home" => %{"driver" => "codex", "config" => %{"setupMode" => "managed"}},
              "claude-work" => %{
                "driver" => "claudeAgent",
                "config" => %{"setupMode" => "managed"}
              }
            }
          },
          elem(Settings.get(), 1)
        )

      assert ChatGpt.managed?("codex")
      refute ChatGpt.managed?("codex-work")
      assert ChatGpt.managed?("codex-home")
      refute ChatGpt.managed?("claude-work")
      refute ChatGpt.managed?(nil)

      # #3620: HAL-C2 moves a managed instance's login, so its Codex keeps it in the file.
      file = ["-c", ~s(cli_auth_credentials_store="file")]
      assert HalC2.Codex.Provider.launch_args("codex-home") == {:ok, file}
      assert HalC2.Codex.Provider.launch_args("codex-work") == {:ok, []}
    end
  end
end

defmodule HalC2.Codex.ChatGptTest do
  # The checks around a ChatGPT sign-in run through HAL-C2: which link is OpenAI's,
  # which pasted address is the sign-in's callback, and which instance is managed.
  use ExUnit.Case, async: false

  alias HalC2.Codex.ChatGpt
  alias HalC2.ProviderUsageLimits.Codex, as: Usage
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
            "http://127.0.0.1:1455/auth/callback?code=c1",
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

    test "refuses another sign-in's state, a missing or doubled answer, and a huge address",
         %{pending: pending} do
      callback = "http://localhost:1455/auth/callback?"

      assert {:error, "This callback address belongs to another ChatGPT sign-in."} =
               ChatGpt.validate_callback(pending, callback <> "code=c1&state=s2")

      for query <- ["state=s1", "code=&state=s1", "code=c1&error=x", "code=c1&code=c2"] do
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
        state |> Map.delete(:kind) |> Map.update!(:flow, &Map.delete(&1, :kind))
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
    # switch finds it written; the account remembered from before is signed out.
    test "a switch while the sign-in verifies drops the login Codex wrote", %{port: port} do
      HalC2.Test.Env.put_system("FAKE_CODEX_ACCOUNT_READ_HANG", "1")
      remember_old_account()
      {:ok, _} = HalC2.ProviderAuth.subscribe("codex", self())
      {:ok, %{"flowId" => flow}} = HalC2.ProviderAuth.start(%{"instanceId" => "codex"})
      %{"interaction" => %{"url" => url}} = await_phase(flow, "waiting")
      sign_in(url, port)
      await_phase(flow, "verifying")
      assert File.exists?(login_file())

      set_mode(%{"setupMode" => "existing"})

      await_phase(flow, "cancelled")
      refute File.exists?(login_file())
      assert %{"email" => "old@example.com", "signedIn" => false} = ChatGpt.record("codex")
    end

    # #3562: a sign-in over a login the instance had leaves that very login, owner-only.
    test "a switch while a new sign-in verifies puts back the login the instance had",
         %{port: port} do
      HalC2.Test.Env.put_system("FAKE_CODEX_ACCOUNT_READ_HANG", "1")
      File.write!(login_file(), ~s({"fake_account":{"email":"old@example.com"}}))
      File.chmod!(login_file(), 0o600)
      had = File.read!(login_file())
      remember_old_account()
      {:ok, _} = HalC2.ProviderAuth.subscribe("codex", self())
      {:ok, %{"flowId" => flow}} = HalC2.ProviderAuth.start(%{"instanceId" => "codex"})
      %{"interaction" => %{"url" => url}} = await_phase(flow, "waiting")
      sign_in(url, port)
      await_phase(flow, "verifying")
      assert File.read!(login_file()) != had

      # The login the flow notes is never in the process's printed status.
      [{server, _}] = Registry.lookup(HalC2.ProviderAuth.Registry, "codex")
      assert :sys.get_state(server).flow.before.login == had
      refute inspect(:sys.get_status(server), limit: :infinity) =~ "fake_account"

      set_mode(%{"setupMode" => "existing"})

      await_phase(flow, "cancelled")
      assert File.read!(login_file()) == had
      assert Bitwise.band(File.stat!(login_file()).mode, 0o777) == 0o600
      assert %{"email" => "old@example.com", "signedIn" => true} = ChatGpt.record("codex")
    end

    test "a switch heard before the sign-in's end drops its login", %{port: port} do
      remember_old_account()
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
      refute File.exists?(login_file())
      assert %{"email" => "old@example.com", "signedIn" => false} = ChatGpt.record("codex")
    end

    test "a sign-in cancelled as it finishes keeps nothing of it", %{port: port} do
      remember_old_account()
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

      refute File.exists?(login_file())
      assert %{"email" => "old@example.com", "signedIn" => false} = ChatGpt.record("codex")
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

    # #3619: a login that could not be read was noted as none, so a cancel removed it.
    test "a sign-in does not start over a login it cannot read" do
      File.mkdir_p!(login_file())

      assert {:error, %{"detail" => detail}} =
               HalC2.ProviderAuth.start(%{"instanceId" => "codex"})

      assert detail =~ "could not read this Codex's ChatGPT login"
      refute HalC2.ProviderAuth.signing_in?("codex")
      assert File.dir?(login_file())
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

    # #3619: a probe while the sign-in ran showed its account, and the cancel left it shown.
    test "a sign-in's rollback shows the account it put back" do
      start_supervised!(HalC2.ProviderUsageLimits)
      :ok = HalC2.ProviderUsageLimits.refresh([])
      other = %{"type" => "chatgpt", "email" => "other@example.com", "planType" => "pro"}
      had = %{"email" => "old@example.com", "planType" => "plus", "signedIn" => true}

      for {before, shown} <- [
            {%{login: "{}", record: had}, %{"email" => "old@example.com", "type" => "chatgpt"}},
            {%{login: nil, record: had}, %{"status" => "unauthenticated"}},
            {%{login: nil, record: nil}, %{"status" => "unauthenticated"}}
          ] do
        HalC2.ProviderUsageLimits.remember_account("codex", Usage.account(other))
        :ok = ChatGpt.discard("codex", nil, before)
        # The account arrives as a cast; this call lands after it.
        :sys.get_state(HalC2.ProviderUsageLimits)
        entry = HalC2.ProviderUsageLimits.put(%{"instanceId" => "codex", "auth" => %{}})
        assert Map.take(entry["auth"], Map.keys(shown)) == shown
        refute entry["auth"]["email"] == "other@example.com"
      end
    end

    # #3619: the rollback ran on the sign-in's process and raised when it could not
    # write the login back, so a cancel crashed it and left the sign-in's login.
    test "a cancel that cannot put the login back ends failed, signed out" do
      had_login()
      home = ChatGpt.home("codex")
      {:ok, _} = HalC2.ProviderAuth.subscribe("codex", self())
      {:ok, %{"flowId" => flow}} = HalC2.ProviderAuth.start(%{"instanceId" => "codex"})
      await_phase(flow, "waiting")
      [{server, _}] = Registry.lookup(HalC2.ProviderAuth.Registry, "codex")

      # The instance's home is gone, and its folder cannot be written to make it again.
      File.rm_rf!(home)
      File.chmod!(Path.dirname(home), 0o500)
      on_exit(fn -> File.chmod(Path.dirname(home), 0o700) end)

      {reply, log} =
        ExUnit.CaptureLog.with_log(fn ->
          HalC2.ProviderAuth.cancel(%{"instanceId" => "codex", "flowId" => flow})
        end)

      assert {:ok, %{"phase" => "failed", "message" => message}} = reply
      assert message =~ "could not put this Codex's ChatGPT account back"
      assert message =~ "Codex is signed out: sign in again."
      assert log =~ "codex codex: the ChatGPT account it had before a sign-in was not put back"
      assert Process.alive?(server)
      refute HalC2.ProviderAuth.signing_in?("codex")
      refute File.exists?(Path.join(home, "auth.json"))
      assert %{"email" => "old@example.com", "signedIn" => false} = ChatGpt.record("codex")
    end

    # #3619: when the sign-in's login cannot be removed either, the user is told.
    test "a rollback that cannot remove the sign-in's login says so" do
      File.mkdir_p!(Path.join(login_file(), "in-the-way"))
      before = %{login: "{}", record: %{"email" => "old@example.com", "signedIn" => true}}

      assert {:error, message} = ChatGpt.discard("codex", nil, before)
      assert message =~ "could not put this Codex's ChatGPT account back"
      assert message =~ "may still be signed in with the account the sign-in connected"
      assert %{"email" => "old@example.com", "signedIn" => false} = ChatGpt.record("codex")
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

        flow = state.flow |> Map.drop([:kind, :before]) |> Map.put(:worker, fake)
        %{Map.delete(state, :kind) | flow: flow}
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

    defp login_file, do: Path.join(ChatGpt.home("codex"), "auth.json")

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
          0
        )

      assert ChatGpt.managed?("codex")
      refute ChatGpt.managed?("codex-work")
      assert ChatGpt.managed?("codex-home")
      refute ChatGpt.managed?("claude-work")
      refute ChatGpt.managed?(nil)
    end
  end
end

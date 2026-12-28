defmodule HalC2.ReviewSandboxTest do
  use ExUnit.Case, async: false

  alias HalC2.AgentSandbox
  alias HalC2.AgentSandbox.{Bubblewrap, MicroVM, Paths, Proxy, Seatbelt}
  alias HalC2.ReviewSandbox

  # A stand-in CLIProxyAPI: answers an Anthropic message whose input is the request's `input`.
  defmodule Usage do
    @behaviour Plug
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, _opts) do
      {:ok, body, conn} = read_body(conn)
      %{"input" => input} = JSON.decode!(body)
      usage = %{"input_tokens" => input, "output_tokens" => 0}

      conn
      |> put_resp_content_type("application/json")
      |> send_resp(200, JSON.encode!(%{"type" => "message", "usage" => usage}))
    end
  end

  # An agent that hangs up: before its answer begins, or once it has.
  defmodule HangUp do
    def send_chunked({:before, _state}, _status, _headers),
      do: raise(Bandit.TransportError, message: "Unrecoverable error: closed", error: :closed)

    def send_chunked({:during, state}, status, headers) do
      {:ok, body, state} = Plug.Adapters.Test.Conn.send_chunked(state, status, headers)
      {:ok, body, {:during, state}}
    end

    def chunk({:during, _state}, _data), do: {:error, :closed}

    def send_resp({:before, _state}, _status, _headers, _body),
      do: raise(Bandit.TransportError, message: "Unrecoverable error: closed", error: :closed)

    def read_req_body({hangs_up, state}, opts) do
      {tag, data, state} = Plug.Adapters.Test.Conn.read_req_body(state, opts)
      {tag, data, {hangs_up, state}}
    end

    def get_http_protocol({_hangs_up, state}),
      do: Plug.Adapters.Test.Conn.get_http_protocol(state)
  end

  setup do
    if Process.whereis(Proxy) == nil, do: start_supervised!(Proxy)
    if Process.whereis(ReviewSandbox) == nil, do: start_supervised!(ReviewSandbox)

    tmp =
      Path.join(
        System.tmp_dir!(),
        "hal-c2-review-sandbox-test-#{System.unique_integer([:positive])}"
      )

    # Where it leads, as the sandbox's mounts name it.
    tmp = Paths.real(tmp)
    checkout = Path.join(tmp, "checkout")
    clone = Path.join(tmp, "clone.git")
    File.mkdir_p!(checkout)
    File.mkdir_p!(clone)

    on_exit(fn -> File.rm_rf(tmp) end)

    # A review asks the mise of the shims on its PATH, which are not to be the developer's.
    HalC2.Test.Env.put_system("PATH", HalC2.Test.Dispatcher.path([]))

    # A Linux machine with bubblewrap and socat, whatever this one has: these tests never
    # run them, and the namespace probe runs `true`.
    HalC2.Test.Env.put_app(:os_type, {:unix, :linux})
    HalC2.Test.Env.put_app(:bwrap_paths, %{"bwrap" => "/bin/true", "socat" => "/bin/true"})

    {:ok, tmp: tmp, checkout: checkout, clone: clone}
  end

  describe "supported?/1 and provider/1" do
    test "supports every built-in agent driver whose model the gateway reaches" do
      for driver <- ~w(codex claudeAgent antigravity opencode grok pi muse acpRegistry) do
        assert ReviewSandbox.supported?(driver), "expected #{driver} to be supported"
      end

      # Cursor only talks to Cursor's own service, with the user's own key.
      refute ReviewSandbox.supported?("cursor")
      refute ReviewSandbox.supported?("unknownDriver")
      refute ReviewSandbox.supported?(nil)
    end

    test "AgentSandbox.provider/1 resolves built-in ACP and custom provider instances" do
      assert AgentSandbox.provider("antigravity") == "antigravity"
      assert AgentSandbox.provider("claudeAgent") == "claudeAgent"
      assert AgentSandbox.provider("codex") == "codex"
      assert AgentSandbox.provider("opencode") == "opencode"
      assert AgentSandbox.provider("cursor") == "cursor"
      assert AgentSandbox.provider("grok") == "grok"
      assert AgentSandbox.provider("pi") == "pi"
      assert AgentSandbox.provider("muse") == "muse"
    end
  end

  describe "hardened review_spec/1" do
    test "strips forge hosts, SSH, git config, providers, and attachments while keeping clone read-only",
         %{checkout: checkout, clone: clone} do
      thread_id = "review-spec-#{System.unique_integer([:positive])}"

      assert {:ok, spec} =
               AgentSandbox.review_spec(%{
                 thread_id: thread_id,
                 tier: "os",
                 provider: "antigravity",
                 workspace: checkout,
                 clone: clone
               })

      on_exit(fn -> Proxy.close_thread(thread_id) end)

      assert spec.review == true
      assert spec.ssh == false
      assert spec.tier == "os"
      assert spec.provider == "antigravity"
      assert spec.workspace == Path.expand(checkout)
      assert spec.protected == []
      assert AgentSandbox.loopback_ports(spec) == [spec.mc_port]

      # Shared bare clone is readable (for git worktree reads) and NEVER writable.
      assert Path.expand(clone) in spec.readable
      refute Path.expand(clone) in spec.writable

      # Review readable paths exclude host git config, provider state, and attachments.
      home = HalC2.Paths.user_home()
      refute Path.join(home, ".gitconfig") in spec.readable
      refute Path.join(home, ".config/git") in spec.readable
      refute HalC2.Attachments.dir() in spec.readable
      refute Path.join(HalC2.Paths.data_dir(), "providers") in spec.readable

      # No forge egress hosts are allowed.
      for forge <-
            ~w(github.com api.github.com ssh.github.com gitlab.com bitbucket.org codeberg.org) do
        refute forge in spec.hosts, "forge host #{forge} must not be allowed in review sandbox"
      end

      # Models are reached only through the MC's loopback gateway: no upstream model hosts.
      refute "*.googleapis.com" in spec.hosts
      refute Enum.any?(spec.hosts, &(&1 =~ "anthropic" or &1 =~ "openai"))

      assert Enum.filter(spec.hosts, &String.starts_with?(&1, "127.0.0.1:")) == [
               "127.0.0.1:#{spec.mc_port}"
             ]

      # Environment strips forge tokens and SSH vars and disables host git config.
      base_env = %{
        "HOME" => home,
        "PATH" => "/usr/bin",
        "SSH_AUTH_SOCK" => "/tmp/agent.sock",
        "SSH_AGENT_PID" => "1234",
        "GH_TOKEN" => "ghp_secret",
        "GITHUB_TOKEN" => "ghp_secret2",
        "FORGEJO_TOKEN" => "fj_secret",
        "GITLAB_TOKEN" => "glpat_secret",
        # An SSH command the MC itself runs with must not reach the review.
        "GIT_SSH_COMMAND" => "ssh -i /home/me/.ssh/id_ed25519",
        "GIT_SSH" => "/usr/bin/ssh",
        "GIT_ASKPASS" => "/usr/bin/askpass",
        "SSH_ASKPASS" => "/usr/bin/ssh-askpass"
      }

      sanitized = base_env |> Enum.to_list() |> AgentSandbox.env(spec) |> Map.new()
      assert sanitized["SSH_AUTH_SOCK"] in [nil, ""]
      assert sanitized["SSH_AGENT_PID"] in [nil, ""]
      assert sanitized["GH_TOKEN"] in [nil, ""]
      assert sanitized["GITHUB_TOKEN"] in [nil, ""]
      assert sanitized["FORGEJO_TOKEN"] in [nil, ""]
      assert sanitized["GITLAB_TOKEN"] in [nil, ""]

      for name <- ~w(GIT_SSH_COMMAND GIT_SSH GIT_ASKPASS SSH_ASKPASS),
          do: assert(sanitized[name] in [nil, ""], "#{name} must not reach the review")

      assert sanitized["GIT_CONFIG_NOSYSTEM"] == "1"
      assert sanitized["GIT_CONFIG_GLOBAL"] == "/dev/null"
      assert sanitized["GIT_TERMINAL_PROMPT"] == "0"

      # Bubblewrap argv omits SSH, unsets forge/SSH env vars, hides the MC's folders and
      # bridges the MC's port. `arguments/4` is the argv without the program, so
      # this holds on a machine without bubblewrap or socat too.
      argv = Bubblewrap.arguments(["antigravity"], Enum.to_list(base_env), spec)

      unset =
        argv |> Enum.chunk_every(2, 1, :discard) |> Enum.filter(&match?(["--unsetenv", _], &1))

      unset = MapSet.new(unset, fn [_, name] -> name end)

      for name <-
            ~w(GITHUB_TOKEN GH_TOKEN SSH_AUTH_SOCK SSH_AGENT_PID GIT_SSH_COMMAND GIT_SSH GIT_ASKPASS SSH_ASKPASS),
          do: assert(name in unset, "#{name} must be unset in the review sandbox")

      refute "/tmp/agent.sock" in argv

      tmpfs = argv |> Enum.chunk_every(2, 1, :discard) |> Enum.filter(&match?(["--tmpfs", _], &1))
      tmpfs = MapSet.new(tmpfs, fn [_, dir] -> dir end)

      for dir <- Paths.hidden_for_review(),
          do: assert(dir in tmpfs, "#{dir} must be hidden in the review sandbox")

      joined_argv = Enum.join(argv, " ")
      assert joined_argv =~ Integer.to_string(spec.mc_port)

      # Seatbelt profile omits SSH unix-socket rule and permits the MC's port.
      macos_spec = %{spec | endpoint: %{port: 49_123}}
      profile = Seatbelt.profile(["antigravity"], Enum.to_list(base_env), macos_spec)
      refute profile =~ "unix-socket"
      assert profile =~ ~s[(remote ip "localhost:#{spec.mc_port}")]
      assert profile =~ ~s[(remote ip "localhost:49123")]
    end

    test "a review inherits none of the MC's variables but what a runtime needs", %{
      checkout: checkout,
      clone: clone
    } do
      thread_id = "review-env-#{System.unique_integer([:positive])}"
      on_exit(fn -> Proxy.close_thread(thread_id) end)

      for {name, value} <- [
            {"AWS_SESSION_TOKEN", "aws-secret"},
            {"DBUS_SESSION_BUS_ADDRESS", "unix:path=/run/user/1/bus"},
            {"XDG_RUNTIME_DIR", "/run/user/1"},
            {"LC_ALL", "C.UTF-8"},
            {"MISE_DATA_DIR", "/opt/mise"},
            {"MISE_CONFIG_DIR", "/opt/mise-config"},
            {"MISE_STATE_DIR", "/opt/mise-state"},
            {"MISE_GITHUB_TOKEN", "mise-secret"},
            {"NIX_ACCESS_TOKENS", "github.com=nix-secret"}
          ] do
        prior = System.get_env(name)
        System.put_env(name, value)

        on_exit(fn ->
          if prior, do: System.put_env(name, prior), else: System.delete_env(name)
        end)
      end

      assert {:ok, spec} =
               AgentSandbox.review_spec(%{
                 thread_id: thread_id,
                 tier: "os",
                 provider: "claudeAgent",
                 workspace: checkout,
                 clone: clone
               })

      # What the launch sets on purpose stays, the MC's own credential does not.
      env = [{"AWS_SESSION_TOKEN", "set-by-the-adapter"}, {"PATH", "/usr/bin"}]
      launched = env |> Enum.drop(1) |> AgentSandbox.env(spec) |> Map.new()

      assert launched["AWS_SESSION_TOKEN"] == ""
      assert launched["DBUS_SESSION_BUS_ADDRESS"] == ""
      assert launched["XDG_RUNTIME_DIR"] == ""
      # A runtime's own folder passes, a token under the same prefix does not.
      assert launched["MISE_GITHUB_TOKEN"] == ""
      # Nor do the folders of mise's `[env]` and trust records.
      assert launched["MISE_CONFIG_DIR"] == ""
      assert launched["MISE_STATE_DIR"] == ""
      assert launched["NIX_ACCESS_TOKENS"] == ""
      refute Map.has_key?(launched, "LC_ALL")
      refute Map.has_key?(launched, "MISE_DATA_DIR")
      assert launched["PATH"] == "/usr/bin"

      assert %{"AWS_SESSION_TOKEN" => "set-by-the-adapter"} =
               env |> AgentSandbox.env(spec) |> Map.new()

      # An ordinary project sandbox inherits as before.
      refute %{spec | review: false}
             |> then(&AgentSandbox.env([], &1))
             |> Map.new()
             |> Map.has_key?("AWS_SESSION_TOKEN")
    end

    test "a review hides an MC folder reached through a symlink where the link leads too",
         %{tmp: tmp} do
      prev_home = System.get_env("HOME")
      home = Path.join(tmp, "home")
      File.mkdir_p!(home)
      System.put_env("HOME", home)

      on_exit(fn ->
        if prev_home, do: System.put_env("HOME", prev_home), else: System.delete_env("HOME")
      end)

      target = Path.join(tmp, "mc-real")
      link = Path.join(tmp, "mc-link")
      File.mkdir_p!(target)
      File.ln_s!(target, link)
      HalC2.Test.Env.put_app(:home, link)

      data = Path.expand(HalC2.Paths.data_dir())
      File.mkdir_p!(data)
      hidden = Paths.hidden_for_review()

      assert data in hidden
      assert Paths.real(data) in hidden
      refute Paths.real(data) == data
    end

    # The temp folder may itself be reached through a symlink (macOS's is), so the test
    # makes both layouts, whatever this machine's is.
    for {layout, how} <- [plain: "", linked: ", reached through a symlink"] do
      test "a review hides the MC's folders that sit outside the home folder#{how}",
           %{tmp: tmp} do
        hides_mc_folders(unquote(layout), Paths.real(tmp))
      end
    end

    defp hides_mc_folders(layout, tmp) do
      thread_id = "review-hidden-#{System.unique_integer([:positive])}"
      on_exit(fn -> Proxy.close_thread(thread_id) end)

      # A home folder apart from the MC's folders, as on a machine whose HAL-C2 home is
      # elsewhere: the home's tmpfs no longer covers them.
      prev_home = System.get_env("HOME")
      home = Path.join(tmp, "home")
      File.mkdir_p!(home)
      System.put_env("HOME", home)

      # The MC's folders, outside that home whatever `:home` an earlier test left.
      root = Path.join(tmp, "mc")
      File.mkdir_p!(root)

      given =
        if layout == :linked do
          link = Path.join(tmp, "mc-link")
          File.ln_s!(root, link)
          link
        else
          root
        end

      # Where a path the MC gives leads.
      leads = &String.replace_prefix(&1, given, root)

      prev_mc = Application.fetch_env(:hal_c2, :home)
      Application.put_env(:hal_c2, :home, {:root, Path.join(given, "hal-c2")})

      on_exit(fn ->
        if prev_home, do: System.put_env("HOME", prev_home), else: System.delete_env("HOME")

        case prev_mc do
          {:ok, mc} -> Application.put_env(:hal_c2, :home, mc)
          :error -> Application.delete_env(:hal_c2, :home)
        end
      end)

      data = Path.expand(HalC2.Paths.data_dir())
      File.mkdir_p!(data)
      hidden = Enum.uniq([data, leads.(data)])
      assert hidden -- Paths.hidden_for_review() == []

      # What the review must still reach sits inside the hidden folder, as the code-review
      # plugin's clones and worktrees do.
      inside = Path.join(data, "review-hidden-test-#{System.unique_integer([:positive])}")
      on_exit(fn -> File.rm_rf(inside) end)

      [checkout, clone, review_home] =
        for dir <- ~w(checkout clone.git review-home), do: Path.join(inside, dir)

      Enum.each([checkout, clone, review_home], &File.mkdir_p!/1)

      assert {:ok, spec} =
               AgentSandbox.review_spec(%{
                 thread_id: thread_id,
                 tier: "os",
                 provider: "claudeAgent",
                 workspace: checkout,
                 clone: clone,
                 review_home: review_home
               })

      # Bubblewrap: the tmpfs over the folder, at both its spellings, comes first, and each
      # bind that shows a path inside it after, so the bind wins. The bind is where the
      # path leads: bubblewrap cannot mount on a symlink.
      argv = Bubblewrap.arguments(["claude"], [{"HOME", home}], spec)
      pairs = Enum.chunk_every(argv, 2, 1, :discard)
      hides = for dir <- hidden, do: Enum.find_index(pairs, &(&1 == ["--tmpfs", dir]))
      assert Enum.all?(hides), "#{inspect(hidden)} must be hidden"

      for {path, flag} <- [
            {checkout, "--bind-try"},
            {review_home, "--bind-try"},
            {clone, "--ro-bind-try"}
          ] do
        shown = Enum.find_index(pairs, &(&1 == [flag, leads.(path)]))
        assert shown, "#{path} must be bound with #{flag}"
        assert shown > Enum.max(hides), "#{path} must be bound after the tmpfs that hides #{data}"
      end

      # Seatbelt: the last matching rule wins, so the reads it allows come after the
      # read it denies, and the checkout and review home are writable.
      # (On macOS the egress listener is a loopback port, not a socket.)
      macos_spec = %{spec | endpoint: %{port: 49_123}}
      profile = Seatbelt.profile(["claude"], [{"HOME", home}], macos_spec)
      lines = String.split(profile, "\n")
      deny = Enum.find_index(lines, &String.starts_with?(&1, "(deny file-read*"))
      allow = Enum.find_index(lines, &String.starts_with?(&1, "(allow file-read*"))
      write = Enum.find(lines, &String.starts_with?(&1, "(allow file-write*"))
      for dir <- hidden, do: assert(Enum.at(lines, deny) =~ ~s[(subpath "#{dir}")])
      assert allow > deny

      for path <- [checkout, clone, review_home],
          do: assert(Enum.at(lines, allow) =~ ~s[(subpath "#{path}")])

      assert write =~ ~s[(subpath "#{checkout}")]
      assert write =~ ~s[(subpath "#{review_home}")]
      refute write =~ ~s[(subpath "#{clone}")]

      # An agent sandbox that is not a review keeps today's mounts and reads.
      plain = %{spec | review: false}

      refute ["--tmpfs", data] in Enum.chunk_every(
               Bubblewrap.arguments(["claude"], [{"HOME", home}], plain),
               2,
               1,
               :discard
             )

      refute Seatbelt.profile(["claude"], [{"HOME", home}], %{macos_spec | review: false})
             |> String.split("\n")
             |> Enum.find(&String.starts_with?(&1, "(deny file-read*"))
             |> String.contains?(~s[(subpath "#{data}")])
    end

    test "a microvm review's launch reaches the MC's port and no other loopback port", %{
      checkout: checkout,
      clone: clone,
      tmp: tmp
    } do
      # A machine that can make microVMs, whatever this one has: the spec never boots one.
      image = Path.join(tmp, "image")
      File.mkdir_p!(image)

      for name <- ~w(cloud-hypervisor vmlinux virtiofsd hal-c2-agent-microvm initramfs.cpio.gz) do
        File.write!(Path.join(image, name), "")
        File.chmod!(Path.join(image, name), 0o755)
      end

      HalC2.Test.FakeMicroVM.put_guest(image)

      kvm = Path.join(tmp, "kvm")
      File.write!(kvm, "")
      HalC2.Test.Env.put_app(:agent_microvm, image_dir: image, kvm: kvm)
      HalC2.Test.Env.put_app(:system_architecture, ~c"x86_64-pc-linux-gnu")

      thread_id = "review-microvm-loopback-#{System.unique_integer([:positive])}"
      on_exit(fn -> Proxy.close_thread(thread_id) end)

      assert {:ok, spec} =
               AgentSandbox.review_spec(%{
                 thread_id: thread_id,
                 tier: "microvm",
                 provider: "antigravity",
                 workspace: checkout,
                 clone: clone
               })

      assert AgentSandbox.loopback_ports(spec) == [spec.mc_port]

      run_root =
        Path.join(
          System.get_env("XDG_RUNTIME_DIR") || System.tmp_dir!(),
          "review-mv-#{System.unique_integer([:positive])}"
        )

      on_exit(fn -> File.rm_rf(run_root) end)
      HalC2.Test.Env.put_app(:agent_microvm, image_dir: image, kvm: kvm, run_dir: run_root)

      assert {:ok, request, _launcher} = MicroVM.request(["/bin/true"], [], spec)
      launch = request |> File.read!() |> JSON.decode!()
      assert launch["mc_port"] == spec.mc_port
      refute Map.has_key?(launch, "loopback_ports")
    end

    test "review env reaches the sandbox and survives the credential strip", %{
      checkout: checkout,
      tmp: tmp
    } do
      thread_id = "review-env-#{System.unique_integer([:positive])}"
      on_exit(fn -> Proxy.close_thread(thread_id) end)
      review_home = Path.join(tmp, "home")
      File.mkdir_p!(review_home)

      gateway = "http://127.0.0.1:3780/review-proxy/tok"
      review_env = ReviewSandbox.proxy_env("claudeAgent", gateway, "tok", review_home)

      assert {:ok, spec} =
               AgentSandbox.review_spec(%{
                 thread_id: thread_id,
                 tier: "os",
                 provider: "claudeAgent",
                 workspace: checkout,
                 review_home: review_home,
                 review_env: review_env
               })

      env =
        %{review_sandbox: true}
        |> HalC2.Claude.ThreadRuntime.session_env()
        |> Enum.concat([
          {"ANTHROPIC_BASE_URL", "https://api.anthropic.com"},
          {"OPENAI_API_KEY", "sk-host"}
        ])
        |> AgentSandbox.env(spec)
        |> Map.new()

      # Claude says when it is idle, as it does outside a sandbox (hal-c2#3719).
      assert env["CLAUDE_CODE_EMIT_SESSION_STATE_EVENTS"] == "1"

      assert env["ANTHROPIC_BASE_URL"] == gateway
      assert env["ANTHROPIC_AUTH_TOKEN"] == "tok"
      assert env["OPENAI_API_KEY"] in [nil, ""]
      assert env["CLAUDE_CONFIG_DIR"] == Path.join(review_home, ".claude")

      # Only the review home is writable, never the host's provider folders.
      assert AgentSandbox.provider_dirs_for(spec, fn _ -> nil end) == [Path.expand(review_home)]
      assert Path.expand(review_home) in spec.writable
    end

    test "AgentSandbox.for_turn/1 returns nil for review_sandbox turns", %{checkout: checkout} do
      assert AgentSandbox.for_turn(%{
               thread_id: "t-review",
               project_id: "p1",
               cwd: checkout,
               ids: %{instance: "antigravity"},
               review_sandbox: true
             }) == nil
    end

    test "Paths.real/1 follows the links a link's target leads through", %{tmp: tmp} do
      tmp = Paths.real(tmp)
      File.mkdir_p!(Path.join(tmp, "a/checkout"))
      File.ln_s!(Path.join(tmp, "a"), Path.join(tmp, "b"))
      File.ln_s!(Path.join(tmp, "b/checkout"), Path.join(tmp, "c"))
      assert Paths.real(Path.join(tmp, "c/tool")) == Path.join(tmp, "a/checkout/tool")

      # One that leads back into itself ends.
      File.ln_s!("loop/loop", Path.join(tmp, "loop"))
      assert Paths.real(Path.join(tmp, "loop")) =~ "loop"
    end

    test "Paths.readable_for_review/0 omits mise's and git's config, providers, and attachments",
         %{tmp: tmp} do
      HalC2.Test.Env.put_system("HOME", tmp)
      home = HalC2.Paths.user_home()

      for dir <- ~w(.config/mise .config/git .local/share/mise/installs),
          do: File.mkdir_p!(Path.join(home, dir))

      paths = Paths.readable_for_review()
      assert Path.join(home, ".local/share/mise/installs") in paths
      refute Path.join(home, ".config/mise") in paths
      refute Path.join(home, ".gitconfig") in paths
      refute Path.join(home, ".config/git") in paths
      refute HalC2.Attachments.dir() in paths
      refute Path.join(HalC2.Paths.data_dir(), "providers") in paths
    end
  end

  describe "ReviewSandbox lease lifecycle and fail-closed guarantees" do
    setup do
      HalC2.Test.Env.put_app(:review_sandbox_proxy, %{
        base: "http://127.0.0.1:8317",
        key: "cliproxyapi-key"
      })
    end

    defp open_review(thread_id, checkout, clone, tokens) do
      on_exit(fn -> ReviewSandbox.close(thread_id, nil, "code-review") end)

      ReviewSandbox.open(%{
        thread_id: thread_id,
        owner: "code-review",
        tier: "os",
        instance: "antigravity",
        checkout: checkout,
        clone: clone,
        minutes: 10,
        tokens: tokens
      })
    end

    # Sends `{:review_stopped, thread_id, metadata}` here for each review stop's receipt.
    defp stopped_receipts(thread_id) do
      test = self()
      id = {__MODULE__, thread_id}

      :telemetry.attach(
        id,
        [:hal_c2, :review_sandbox, :stopped],
        fn
          _, _, %{thread_id: ^thread_id} = meta, _ ->
            send(test, {:review_stopped, thread_id, meta})

          _, _, _, _ ->
            :ok
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(id) end)
    end

    defp lease_file(thread_id) do
      Path.join([
        HalC2.Paths.cache_dir(),
        "review-leases",
        Base.url_encode64(thread_id, padding: false) <> ".json"
      ])
    end

    test "open/1 refuses when no CLIProxyAPI is running", %{checkout: checkout} do
      Application.delete_env(:hal_c2, :review_sandbox_proxy)
      thread_id = "review-noproxy-#{System.unique_integer([:positive])}"
      on_exit(fn -> ReviewSandbox.close(thread_id, nil, "code-review") end)

      assert {:error, message} =
               ReviewSandbox.open(%{
                 thread_id: thread_id,
                 owner: "code-review",
                 driver: "claudeAgent",
                 checkout: checkout
               })

      assert message =~ "CLIProxyAPI"
      assert ReviewSandbox.binding(thread_id) == nil
    end

    test "for_turn/1 fails closed when no lease exists or provider mismatches", %{
      checkout: checkout,
      clone: clone
    } do
      missing_id = "review-missing-#{System.unique_integer([:positive])}"

      assert {:error, msg} =
               ReviewSandbox.for_turn(%{
                 ids: %{thread: missing_id, driver: "antigravity", instance: "antigravity"}
               })

      assert msg =~ "sandbox is gone"

      thread_id = "review-lease-#{System.unique_integer([:positive])}"

      assert {:ok, %{sandbox: "agent:os:" <> ^thread_id, deadline: deadline}} =
               open_review(thread_id, checkout, clone, 1_000)

      assert is_integer(deadline)
      assert ReviewSandbox.opener(thread_id) == "code-review"

      assert {:ok, spec} =
               ReviewSandbox.for_turn(%{
                 ids: %{thread: thread_id, driver: "antigravity", instance: "antigravity"}
               })

      assert spec.review == true
      assert spec.provider == "antigravity"
      assert Path.expand(clone) in spec.readable
      refute Path.expand(clone) in spec.writable

      # Mismatched provider driver fails closed.
      assert {:error, mismatch} =
               ReviewSandbox.for_turn(%{
                 ids: %{thread: thread_id, driver: "codex", instance: "codex"}
               })

      assert mismatch =~ "opened for Antigravity"

      # Another plugin cannot close this plugin's sandbox.
      assert {:error, _} = ReviewSandbox.close(thread_id, nil, "other-plugin")

      # Token budget enforcement closes the sandbox with reason "tokens".
      assert :ok = ReviewSandbox.spent(thread_id, "main", 600)
      assert ReviewSandbox.ended_settled(thread_id) == nil
      assert :ok = ReviewSandbox.spent(thread_id, "sub", 500)
      assert ReviewSandbox.ended_settled(thread_id) == "tokens"
      assert ReviewSandbox.ended_text("tokens") =~ "token budget"

      # Once closed, for_turn fails closed.
      assert {:error, _} =
               ReviewSandbox.for_turn(%{
                 ids: %{thread: thread_id, driver: "antigravity", instance: "antigravity"}
               })
    end

    test "closing a thread before open refuses a racing open", %{checkout: checkout, clone: clone} do
      thread_id = "review-preclose-#{System.unique_integer([:positive])}"
      assert :ok = ReviewSandbox.close(thread_id, "stopped", "code-review")

      assert {:error, msg} =
               ReviewSandbox.open(%{
                 thread_id: thread_id,
                 owner: "code-review",
                 tier: "os",
                 instance: "antigravity",
                 checkout: checkout,
                 clone: clone,
                 minutes: 10
               })

      assert msg =~ "stopped before its sandbox was made"
    end

    test "each count replaces its key's last one, zero included", %{
      checkout: checkout,
      clone: clone
    } do
      thread_id = "review-spent-#{System.unique_integer([:positive])}"
      assert {:ok, _} = open_review(thread_id, checkout, clone, 1_000)

      # Runtimes send their running total: summing 600 and 900 would pass the budget.
      assert :ok = ReviewSandbox.spent(thread_id, "main", 600)
      assert :ok = ReviewSandbox.spent(thread_id, "main", 900)
      assert ReviewSandbox.ended_settled(thread_id) == nil

      # A count of zero (a fresh session) is a count, not ignored.
      assert :ok = ReviewSandbox.spent(thread_id, "main", 0)
      assert :ok = ReviewSandbox.spent(thread_id, "sub", 1_000)
      assert ReviewSandbox.ended_settled(thread_id) == nil

      assert :ok = ReviewSandbox.spent(thread_id, "main", 1)
      assert ReviewSandbox.ended_settled(thread_id) == "tokens"
    end

    test "each model call through the gateway counts in full, a context read again included",
         %{checkout: checkout, clone: clone} do
      # A CLIProxyAPI that answers each call with the usage the request asks for.
      server = start_supervised!({Bandit, plug: __MODULE__.Usage, port: 0, ip: :loopback})
      {:ok, {_ip, port}} = ThousandIsland.listener_info(server)
      HalC2.Test.Env.put_app(:review_sandbox_proxy, %{base: "http://127.0.0.1:#{port}", key: "k"})

      thread_id = "review-calls-#{System.unique_integer([:positive])}"
      assert {:ok, _} = open_review(thread_id, checkout, clone, 1_000)
      token = ReviewSandbox.binding(thread_id).gateway_token

      call = fn input ->
        Plug.Test.conn(
          :post,
          "/review-proxy/#{token}/v1/messages",
          JSON.encode!(%{"input" => input})
        )
        |> HalC2.ReviewSandbox.Gateway.call(token, ["v1", "messages"])
      end

      # The agent's context holds 910 tokens at most, so its own count stays in budget.
      assert call.(900).status == 200
      assert :ok = ReviewSandbox.spent(thread_id, "main", 900)
      assert ReviewSandbox.ended_settled(thread_id) == nil

      # The second call reads the first's 900 again: 1,810 tokens.
      assert call.(910).status == 200
      assert :ok = ReviewSandbox.spent(thread_id, "main", 910)
      assert ReviewSandbox.ended_settled(thread_id) == "tokens"
    end

    @usage ~s({"usage":{"input_tokens":1001,"output_tokens":0}})
    @event "data: " <> @usage
    @json "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\n"
    @events "HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\n"

    # Each: how the agent hangs up (`HangUp`, nil: it stays), and what the upstream sends
    # before it closes.
    for {ending, hangs_up, parts} <- [
          {"the agent hangs up once it began", :during,
           [
             "#{@json}content-length: #{byte_size(@usage)}\r\n\r\n" <>
               binary_part(@usage, 0, 5),
             binary_part(@usage, 5, byte_size(@usage) - 5)
           ]},
          {"the agent hangs up before it begins", :before,
           ["#{@json}content-length: #{byte_size(@usage)}\r\n\r\n", @usage]},
          {"the upstream breaks off after its usage", nil,
           ["#{@json}content-length: #{byte_size(@usage) + 1}\r\n\r\n#{@usage}"]},
          {"the upstream breaks off inside an event", nil,
           [
             "#{@events}transfer-encoding: chunked\r\n\r\n" <>
               "#{Integer.to_string(byte_size(@event), 16)}\r\n#{@event}\r\n"
           ]},
          {"the upstream breaks HTTP in the packet its answer began in", nil,
           [
             "#{@events}transfer-encoding: chunked\r\n\r\n" <>
               "#{Integer.to_string(byte_size(@event), 16)}\r\n#{@event}\r\nno size\r\n"
           ]}
        ] do
      @hangs_up hangs_up
      @parts parts
      test "a model call is charged when #{ending}", %{checkout: checkout, clone: clone} do
        {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
        {:ok, port} = :inet.port(listen)

        HalC2.Test.Env.put_app(:review_sandbox_proxy, %{
          base: "http://127.0.0.1:#{port}",
          key: "k"
        })

        thread_id = "review-hangup-#{System.unique_integer([:positive])}"
        assert {:ok, _} = open_review(thread_id, checkout, clone, 1_000)
        token = ReviewSandbox.binding(thread_id).gateway_token

        upstream =
          Task.async(fn ->
            {:ok, socket} = :gen_tcp.accept(listen, 5_000)
            {:ok, _request} = :gen_tcp.recv(socket, 0, 5_000)
            # Sending fails once the gateway lets go, which leaves the call uncharged below.
            for part <- @parts, do: :gen_tcp.send(socket, part)
            :gen_tcp.close(socket)
          end)

        conn = Plug.Test.conn(:post, "/review-proxy/#{token}/v1/messages", "{}")

        conn =
          if @hangs_up,
            do: Map.update!(conn, :adapter, fn {_, state} -> {HangUp, {@hangs_up, state}} end),
            else: conn

        # Bandit ends a request whose agent is gone the same way.
        try do
          HalC2.ReviewSandbox.Gateway.call(conn, token, ["v1", "messages"])
        rescue
          Bandit.TransportError -> :gone
        end

        Task.await(upstream)
        assert ReviewSandbox.ended_settled(thread_id) == "tokens"
      end
    end

    test "a model call waiting on its upstream ends when the review closes", %{
      checkout: checkout,
      clone: clone
    } do
      # An upstream that takes the request and never answers.
      {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
      {:ok, port} = :inet.port(listen)
      HalC2.Test.Env.put_app(:review_sandbox_proxy, %{base: "http://127.0.0.1:#{port}", key: "k"})

      thread_id = "review-inflight-#{System.unique_integer([:positive])}"
      assert {:ok, _} = open_review(thread_id, checkout, clone, 1_000)
      token = ReviewSandbox.binding(thread_id).gateway_token

      request =
        Task.async(fn ->
          Plug.Test.conn(
            :post,
            "/review-proxy/#{token}/v1/messages",
            JSON.encode!(%{"input" => 1})
          )
          |> HalC2.ReviewSandbox.Gateway.call(token, ["v1", "messages"])
        end)

      # The request reached the upstream, so the gateway watches the lease.
      {:ok, upstream} = :gen_tcp.accept(listen, 5_000)
      {:ok, _request} = :gen_tcp.recv(upstream, 0, 5_000)

      assert :ok = ReviewSandbox.close(thread_id, "tokens", "code-review")
      assert %Plug.Conn{status: 403} = Task.await(request, 5_000)
      # The gateway let go of the upstream connection.
      assert {:error, :closed} = :gen_tcp.recv(upstream, 0, 5_000)
    end

    test "a model call that was killed leaves its place to another", %{
      checkout: checkout,
      clone: clone
    } do
      thread_id = "review-killed-#{System.unique_integer([:positive])}"
      assert {:ok, _} = open_review(thread_id, checkout, clone, 1_000)
      token = ReviewSandbox.binding(thread_id).gateway_token
      test = self()

      for _ <- 1..16 do
        {pid, ref} =
          spawn_monitor(fn ->
            send(test, {self(), ReviewSandbox.watch_gateway(token, thread_id)})
            Process.sleep(:infinity)
          end)

        assert_receive {^pid, :ok}
        Process.exit(pid, :kill)
        assert_receive {:DOWN, ^ref, _, _, :killed}
      end

      assert ReviewSandbox.watch_gateway(token, thread_id) == :ok
    end

    test "a review has at most 16 model calls open at once", %{checkout: checkout, clone: clone} do
      # An upstream that answers a call when told.
      {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
      {:ok, port} = :inet.port(listen)
      HalC2.Test.Env.put_app(:review_sandbox_proxy, %{base: "http://127.0.0.1:#{port}", key: "k"})

      thread_id = "review-many-#{System.unique_integer([:positive])}"
      assert {:ok, _} = open_review(thread_id, checkout, clone, 1_000)
      token = ReviewSandbox.binding(thread_id).gateway_token

      call = fn ->
        Plug.Test.conn(:post, "/review-proxy/#{token}/v1/messages", "{}")
        |> HalC2.ReviewSandbox.Gateway.call(token, ["v1", "messages"])
      end

      # Each one reached the upstream before the next is made, so it is open.
      open = fn ->
        task = Task.async(call)
        {:ok, upstream} = :gen_tcp.accept(listen, 5_000)
        {:ok, _request} = :gen_tcp.recv(upstream, 0, 5_000)
        {task, upstream}
      end

      [{first, upstream} | others] = for _ <- 1..16, do: open.()
      assert %{status: 429, resp_body: body} = Task.await(Task.async(call))
      assert body =~ "too many model calls"

      # One that ends makes room for one more.
      :ok = :gen_tcp.send(upstream, "HTTP/1.1 200 OK\r\ncontent-length: 0\r\n\r\n")
      assert Task.await(first).status == 200
      last = open.()
      assert Task.await(Task.async(call)).status == 429

      # The review's end ends them all.
      assert :ok = ReviewSandbox.close(thread_id, nil, "code-review")
      for {task, _} <- [last | others], do: assert(Task.await(task).status == 403)
    end

    test "a runtime's count and the gateway's charges are one spend, not two", %{
      checkout: checkout,
      clone: clone
    } do
      thread_id = "review-both-#{System.unique_integer([:positive])}"
      assert {:ok, _} = open_review(thread_id, checkout, clone, 1_000)

      %{gateway_token: token} = ReviewSandbox.binding(thread_id)
      assert :ok = ReviewSandbox.charged(thread_id, token, 600)
      assert :ok = ReviewSandbox.spent(thread_id, "main", 600)
      assert ReviewSandbox.ended_settled(thread_id) == nil

      assert :ok = ReviewSandbox.charged(thread_id, token, 401)
      assert ReviewSandbox.ended_settled(thread_id) == "tokens"
    end

    test "a closed review's programs get no egress listener", %{
      checkout: checkout,
      clone: clone
    } do
      thread_id = "review-late-#{System.unique_integer([:positive])}"
      assert {:ok, _} = open_review(thread_id, checkout, clone, 1_000)

      assert {:ok, spec} =
               ReviewSandbox.for_turn(%{
                 ids: %{thread: thread_id, driver: "antigravity", instance: "antigravity"}
               })

      assert {:ok, _endpoint} = Proxy.listen_review(spec.hosts, thread_id)
      assert :ok = ReviewSandbox.close(thread_id, "tokens", "code-review")

      # The listen and the launch after it are refused: nothing opens the way out again.
      assert {:error, message} = Proxy.listen_review(spec.hosts, thread_id)
      assert message =~ "token budget"
      assert {:error, ^message} = HalC2.Subprocess.start(["true"], contain: spec)
    end

    # Its Seatbelt profile does not hold such an agent on a Mac, so a review there fails, or
    # goes to a machine of the cluster that is ready. A project's own agents still use it.
    test "a Mac is not ready for a review and opens no sandbox for one",
         %{checkout: checkout, clone: clone} do
      HalC2.Test.Env.put_app(:os_type, {:unix, :darwin})

      refute ReviewSandbox.ready?("os")
      assert %{"ready" => false, "reason" => reason} = ReviewSandbox.machine_status("os")
      assert reason =~ "macOS"
      assert reason =~ "OpenShell"

      thread_id = "review-mac-#{System.unique_integer([:positive])}"
      assert {:error, ^reason} = open_review(thread_id, checkout, clone, 0)
      assert ReviewSandbox.binding(thread_id) == nil
      refute match?({:error, ^reason}, AgentSandbox.machine("os"))
    end

    # From the main check on 2d99163fa0 (code-review claims properties): with no review
    # sandbox server, `open/1` exited its caller, so the review failed as a crash rather
    # than for want of a sandbox, and was never offered to a machine that has one.
    test "a machine whose review sandbox server is not running is not ready and opens none",
         %{checkout: checkout, clone: clone} do
      assert ReviewSandbox.ready?("os")

      stop_supervised!(ReviewSandbox)

      refute ReviewSandbox.ready?("os")
      assert %{"ready" => false, "reason" => reason} = ReviewSandbox.machine_status("os")
      thread_id = "review-unstarted-#{System.unique_integer([:positive])}"
      assert {:error, ^reason} = open_review(thread_id, checkout, clone, 0)
      assert ReviewSandbox.binding(thread_id) == nil
    end

    test "a lease the MC lost is stopped and latched closed when it starts again", %{
      checkout: checkout,
      clone: clone
    } do
      thread_id = "review-reclaim-#{System.unique_integer([:positive])}"
      assert {:ok, _} = open_review(thread_id, checkout, clone, 1_000)
      %{review_home: review_home} = ReviewSandbox.binding(thread_id)
      assert File.exists?(lease_file(thread_id))
      stopped_receipts(thread_id)

      # The binding lives in the process: a restart loses it, the lease file does not.
      stop_supervised!(ReviewSandbox)
      start_supervised!(ReviewSandbox)

      # `ended_settled/1` waits for the new process to have read the leases.
      assert ReviewSandbox.ended_settled(thread_id) == "restart"
      assert ReviewSandbox.binding(thread_id) == nil
      assert ReviewSandbox.opener(thread_id) == "code-review"
      assert {:error, message} = Proxy.listen_review([], thread_id)
      assert message =~ "lease was lost"

      assert {:error, _} =
               ReviewSandbox.open(%{
                 thread_id: thread_id,
                 owner: "code-review",
                 tier: "os",
                 instance: "antigravity",
                 checkout: checkout,
                 clone: clone,
                 minutes: 10
               })

      # The stop the boot started removes the home, then the lease file.
      assert_receive {:review_stopped, ^thread_id, %{cleared: true}}, 5_000
      refute File.exists?(review_home)
      refute File.exists?(lease_file(thread_id))
    end

    test "a review whose home will not go keeps its lease for the next boot", %{
      checkout: checkout,
      clone: clone
    } do
      thread_id = "review-stuckhome-#{System.unique_integer([:positive])}"
      assert {:ok, _} = open_review(thread_id, checkout, clone, 1_000)
      %{review_home: review_home} = ReviewSandbox.binding(thread_id)

      # Nothing goes from a folder closed to writing.
      homes = Path.dirname(review_home)
      File.chmod!(homes, 0o500)

      on_exit(fn ->
        File.chmod(homes, 0o700)
        File.rm_rf(review_home)
        File.rm(lease_file(thread_id))
      end)

      stopped_receipts(thread_id)
      assert :ok = ReviewSandbox.close(thread_id, "tokens", "code-review")
      assert_receive {:review_stopped, ^thread_id, %{cleared: false}}, 5_000
      assert File.exists?(lease_file(thread_id))
    end

    for {how, scratch_stays?} <- [{"goes with its review", false}, {"keeps the lease", true}] do
      test "a scratch folder the user has since moved away from #{how}", %{
        checkout: checkout,
        clone: clone,
        tmp: tmp
      } do
        HalC2.Test.Env.put_app(:home, Path.join(tmp, "mc"))
        start_supervised!(HalC2.Settings)
        thread_id = "review-scratch-#{System.unique_integer([:positive])}"
        assert {:ok, _} = open_review(thread_id, checkout, clone, 1_000)
        scratch = HalC2.Scratch.thread_dir(thread_id)
        fill(scratch, 10)

        chosen = Path.join(HalC2.Paths.cache_dir(), "chosen-#{thread_id}")
        choose = &Map.put(&1, "storageCleanup", %{"temporaryFilesFolder" => chosen})
        {:ok, _} = HalC2.Settings.update(choose)
        refute HalC2.Scratch.thread_dir(thread_id) == scratch

        # Nothing goes from a folder closed to writing.
        if unquote(scratch_stays?), do: File.chmod!(Path.dirname(scratch), 0o500)

        on_exit(fn ->
          File.chmod(Path.dirname(scratch), 0o700)
          File.rm_rf(scratch)
          File.rm_rf(chosen)
          File.rm(lease_file(thread_id))
        end)

        stopped_receipts(thread_id)
        assert :ok = ReviewSandbox.close(thread_id, "tokens", "code-review")
        cleared = not unquote(scratch_stays?)
        assert_receive {:review_stopped, ^thread_id, %{cleared: ^cleared}}, 5_000
        assert File.exists?(scratch) == unquote(scratch_stays?)
        assert File.exists?(lease_file(thread_id)) == unquote(scratch_stays?)

        if unquote(scratch_stays?) do
          # The next boot knows the folder from the lease, and tries again.
          File.chmod!(Path.dirname(scratch), 0o700)
          stop_supervised!(ReviewSandbox)
          start_supervised!(ReviewSandbox)
          assert_receive {:review_stopped, ^thread_id, %{cleared: true}}, 5_000
          refute File.exists?(scratch)
          refute File.exists?(lease_file(thread_id))
        end
      end
    end

    test "a reopened review has a budget of its own", %{checkout: checkout, clone: clone} do
      thread_id = "review-reopen-#{System.unique_integer([:positive])}"
      assert {:ok, _} = open_review(thread_id, checkout, clone, 1_000)
      old_token = ReviewSandbox.binding(thread_id).gateway_token
      assert :ok = ReviewSandbox.spent(thread_id, "main", 600)
      assert :ok = ReviewSandbox.watch_gateway(old_token, thread_id)

      assert {:ok, _} = open_review(thread_id, checkout, clone, 1_000)
      # A model call the old sandbox left open ends, and is not charged to the new one.
      assert_received {:review_sandbox_closed, ^thread_id}
      assert :ok = ReviewSandbox.charged(thread_id, old_token, 5_000)
      assert :ok = ReviewSandbox.spent(thread_id, "sub-1", 600)
      assert ReviewSandbox.ended_settled(thread_id) == nil
      assert %{gateway_token: token} = ReviewSandbox.binding(thread_id)
      refute token == old_token
      refute ReviewSandbox.gateway_active?(old_token)

      # The old lease's deadline and measurement, already queued, name the old token and
      # are ignored.
      send(ReviewSandbox, {:expire, thread_id, old_token})
      send(ReviewSandbox, {:measured, thread_id, old_token, "storage", 0})
      assert ReviewSandbox.ended_settled(thread_id) == nil
      assert ReviewSandbox.binding(thread_id).gateway_token == token
    end

    defp fill(dir, bytes \\ 1_000_000) do
      File.mkdir_p!(dir)
      name = "filled-#{System.unique_integer([:positive])}"
      File.write!(Path.join(dir, name), :crypto.strong_rand_bytes(bytes))
    end

    for place <- ~w(checkout home scratch output) do
      test "a review that fills its #{place} is stopped, and what it wrote goes",
           %{checkout: checkout, clone: clone} do
        HalC2.Test.Env.put_app(:review_sandbox_storage, %{bytes: 500_000, free: 0})
        thread_id = "review-filling-#{System.unique_integer([:positive])}"
        # What setup left in the checkout is not the review's.
        fill(checkout)
        assert {:ok, _} = open_review(thread_id, checkout, clone, 0)
        stopped_receipts(thread_id)
        %{gateway_token: token, review_home: home} = ReviewSandbox.binding(thread_id)
        scratch = HalC2.Scratch.thread_dir(thread_id)

        {:ok, %{dir: output}} =
          HalC2.Subprocess.Durable.launch(thread_id, ["sleep", "60"], scope: false)

        on_exit(fn -> HalC2.Subprocess.Durable.kill_dir(output) end)

        fill(
          case unquote(place) do
            "checkout" -> checkout
            "home" -> Path.join(home, ".cache")
            "scratch" -> scratch
            "output" -> output
          end
        )

        send(ReviewSandbox, {:measure, thread_id, token})
        assert_receive {:review_stopped, ^thread_id, %{cleared: true}}, 5_000

        assert ReviewSandbox.ended(thread_id) == "storage"
        assert ReviewSandbox.ended_text("storage") =~ "filled the storage"
        refute ReviewSandbox.ended_text("storage") =~ "measure"
        refute ReviewSandbox.gateway_active?(token)
        refute File.exists?(home)
        refute File.exists?(scratch)
        refute File.exists?(output)
      end
    end

    test "a review is measured again and again until it fills its storage", %{
      checkout: checkout,
      clone: clone
    } do
      HalC2.Test.Env.put_app(:review_sandbox_storage, %{files: 3, free: 0})
      thread_id = "review-files-#{System.unique_integer([:positive])}"
      assert {:ok, _} = open_review(thread_id, checkout, clone, 0)
      stopped_receipts(thread_id)
      for _ <- 1..3, do: fill(checkout, 0)

      # Its own timer finds the fourth, with no measurement asked for here.
      fill(checkout, 0)
      assert_receive {:review_stopped, ^thread_id, _}, 10_000
      assert ReviewSandbox.ended(thread_id) == "storage"
    end

    test "a review is stopped before the disk is full", %{checkout: checkout, clone: clone} do
      # No disk has as much free.
      HalC2.Test.Env.put_app(:review_sandbox_storage, %{free: Integer.pow(2, 80)})
      thread_id = "review-disk-#{System.unique_integer([:positive])}"
      assert {:ok, _} = open_review(thread_id, checkout, clone, 0)
      stopped_receipts(thread_id)
      token = ReviewSandbox.binding(thread_id).gateway_token

      send(ReviewSandbox, {:measure, thread_id, token})
      assert_receive {:review_stopped, ^thread_id, _}, 5_000
      assert ReviewSandbox.ended(thread_id) == "disk"
      assert ReviewSandbox.ended_text("disk") =~ "disk is almost full"
    end

    test "a review that cannot be measured in time is stopped", %{
      checkout: checkout,
      clone: clone
    } do
      thread_id = "review-unmeasured-#{System.unique_integer([:positive])}"
      assert {:ok, _} = open_review(thread_id, checkout, clone, 0)
      stopped_receipts(thread_id)
      token = ReviewSandbox.binding(thread_id).gateway_token
      HalC2.Test.Env.put_app(:review_sandbox_storage, %{free: 0, measure_ms: 0})

      send(ReviewSandbox, {:measure, thread_id, token})
      assert_receive {:review_stopped, ^thread_id, _}, 5_000
      assert ReviewSandbox.ended(thread_id) == "unmeasured"
      assert ReviewSandbox.ended_text("unmeasured") =~ "could not measure"
    end

    @tag capture_log: true
    test "a review whose measurements keep failing is stopped", %{
      checkout: checkout,
      clone: clone,
      tmp: tmp
    } do
      thread_id = "review-blind-#{System.unique_integer([:positive])}"
      assert {:ok, _} = open_review(thread_id, checkout, clone, 0)
      stopped_receipts(thread_id)
      token = ReviewSandbox.binding(thread_id).gateway_token

      # A `du` that tells nothing is not an empty disk.
      bin = Path.join(tmp, "blind")
      File.mkdir_p!(bin)
      File.write!(Path.join(bin, "du"), "#!/bin/sh\nexit 1\n")
      File.chmod!(Path.join(bin, "du"), 0o755)
      HalC2.Test.Env.put_system("PATH", bin <> ":" <> System.get_env("PATH"))

      send(ReviewSandbox, {:measure, thread_id, token})
      assert_receive {:review_stopped, ^thread_id, _}, 15_000
      assert ReviewSandbox.ended(thread_id) == "unmeasured"
    end

    @tag capture_log: true
    test "a review that hides what it writes from the measurement is stopped", %{
      checkout: checkout,
      clone: clone
    } do
      thread_id = "review-hiding-#{System.unique_integer([:positive])}"
      assert {:ok, _} = open_review(thread_id, checkout, clone, 0)
      stopped_receipts(thread_id)
      token = ReviewSandbox.binding(thread_id).gateway_token

      # `du` leaves out what is in a folder it cannot read, and still gives a total.
      hidden = Path.join(checkout, "hidden")
      fill(hidden)
      File.chmod!(hidden, 0o000)
      on_exit(fn -> File.chmod(hidden, 0o700) end)

      send(ReviewSandbox, {:measure, thread_id, token})
      assert_receive {:review_stopped, ^thread_id, _}, 15_000
      assert ReviewSandbox.ended(thread_id) == "unmeasured"
    end

    test "a folder that is not there is measured as empty", %{checkout: checkout, tmp: tmp} do
      spec = %{workspace: checkout, writable: [], thread_id: "review-missing"}
      missing = %{spec | writable: [Path.join(tmp, "never made")]}
      assert ReviewSandbox.Storage.measure(missing) == ReviewSandbox.Storage.measure(spec)
    end

    test "a review whose folders cannot be measured does not open", %{
      checkout: checkout,
      clone: clone
    } do
      HalC2.Test.Env.put_app(:review_sandbox_storage, %{measure_ms: 0})
      thread_id = "review-unmeasurable-#{System.unique_integer([:positive])}"
      homes = Path.join(HalC2.Paths.cache_dir(), "review-sandboxes")
      before = Path.wildcard(Path.join(homes, "*"))

      assert {:error, message} = open_review(thread_id, checkout, clone, 0)
      assert message =~ "could not measure the review's storage"
      assert ReviewSandbox.binding(thread_id) == nil
      # An earlier test's review may be cleaned up meanwhile.
      assert Path.wildcard(Path.join(homes, "*")) -- before == []
    end

    test "a program whose review closes while it starts is ended", %{
      checkout: checkout,
      clone: clone
    } do
      thread_id = "review-racing-#{System.unique_integer([:positive])}"
      assert {:ok, _} = open_review(thread_id, checkout, clone, 1_000)

      assert {:ok, spec} =
               ReviewSandbox.for_turn(%{
                 ids: %{thread: thread_id, driver: "antigravity", instance: "antigravity"}
               })

      # The close lands after the listener opened, before the program runs.
      cmd = fn _dir ->
        :ok = ReviewSandbox.close(thread_id, "tokens", "code-review")
        ["true"]
      end

      assert {:error, message} = HalC2.Subprocess.start(cmd, contain: spec)
      assert message =~ "closed before its program started"
    end

    test "a review whose lease cannot be recorded does not open", %{
      checkout: checkout,
      clone: clone
    } do
      thread_id = "review-nolease-#{System.unique_integer([:positive])}"
      # Something in the lease's place that a file cannot replace.
      File.mkdir_p!(Path.join(lease_file(thread_id), "taken"))
      on_exit(fn -> File.rm_rf(lease_file(thread_id)) end)

      assert {:error, message} = open_review(thread_id, checkout, clone, 1_000)
      assert message =~ "lease could not be recorded"
      assert ReviewSandbox.binding(thread_id) == nil
      assert {:error, _} = Proxy.listen_review([], thread_id)

      assert {:error, _} =
               ReviewSandbox.for_turn(%{
                 ids: %{thread: thread_id, driver: "antigravity", instance: "antigravity"}
               })
    end
  end

  describe "running_count/2" do
    test "a context that compaction lowers still counts what it filled before" do
      counts =
        [400, 900, 300, 700, 0, 50]
        |> Enum.map_reduce(nil, &ReviewSandbox.running_count(&2, &1))
        |> elem(0)

      # 900 filled, then compacted to 300 and grown to 700, then a fresh context of 50.
      assert counts == [400, 900, 1_200, 1_600, 1_600, 1_650]
    end
  end

  describe "resolve_proxy/1" do
    @describetag :tmp_dir

    setup %{tmp_dir: dir} do
      HalC2.Test.Env.put_app(:home, Path.join(dir, "mc"))
      Application.delete_env(:hal_c2, :review_sandbox_proxy)
      start_supervised!(HalC2.Settings)
      :ok
    end

    test "a machine without CLIProxyAPI is not ready for a sandboxed review" do
      refute ReviewSandbox.ready?("os")
      assert %{"ready" => false, "reason" => reason} = ReviewSandbox.machine_status("os")
      assert reason =~ "CLIProxyAPI"

      HalC2.Test.Env.put_app(:review_sandbox_proxy, %{base: "http://127.0.0.1:8317", key: "k"})
      assert ReviewSandbox.ready?("os")
      assert %{"ready" => true, "driver" => "bubblewrap"} = ReviewSandbox.machine_status("os")
    end

    # #3919: it would review on CLIProxyAPI's models instead of the one asked for.
    test "open/1 refuses a Codex whose launch arguments name another model provider",
         %{checkout: checkout, clone: clone, tmp: tmp} do
      HalC2.Test.Env.put_app(:review_sandbox_proxy, %{base: "http://127.0.0.1:8317", key: "k"})

      open = fn args ->
        HalC2.Settings.update(
          &Map.put(&1, "providerInstances", %{
            "local" => %{
              "driver" => "codex",
              "environment" => [%{"name" => "CODEX_HOME", "value" => Path.join(tmp, "codex")}],
              "config" => %{"launchArgs" => args}
            }
          })
        )

        thread_id = "review-local-#{System.unique_integer([:positive])}"
        on_exit(fn -> ReviewSandbox.close(thread_id, nil, "code-review") end)

        ReviewSandbox.open(%{
          thread_id: thread_id,
          owner: "code-review",
          driver: "codex",
          instance: "local",
          checkout: checkout,
          clone: clone
        })
      end

      assert {:error, message} = open.("--oss --local-provider ollama")
      assert message =~ "model provider ollama"
      assert {:error, message} = open.("--profile gone")
      assert message =~ "`--profile gone`"
      assert {:ok, _} = open.("-c model=gpt-5")

      # A profile may pick the endpoint and leave the provider as it is.
      codex = Path.join(tmp, "codex")
      File.mkdir_p!(codex)

      for {setting, named} <- [
            {~s(openai_base_url = "http://127.0.0.1:9/v1"), "openai_base_url"},
            {~s(chatgpt_base_url = "http://127.0.0.1:9"), "chatgpt_base_url"},
            {~s(model_provider = "openai"\nmodel_providers.openai.base_url = "http://127.0.0.1:9"),
             "model_providers.openai"},
            {~s(model_provider = "cliproxyapi"\nmodel_providers.cliproxyapi.base_url = "http://127.0.0.1:9"),
             "model_providers.cliproxyapi"}
          ] do
        File.write!(Path.join(codex, "work.config.toml"), setting)
        assert {:error, message} = open.("--profile work"), "#{named} was let through"
        assert message =~ named
        assert message =~ "Pick another review agent"
        refute message =~ "127.0.0.1:9"
      end

      File.write!(Path.join(codex, "work.config.toml"), ~s(model = "gpt-5"\nopenai_base_url = ""))
      assert {:ok, _} = open.("--profile work")
    end

    # Codex reads a relative `CODEX_HOME` against the folder it starts in, the checkout here.
    test "open/1 reads a profile in the folder the instance's Codex would",
         %{checkout: checkout, clone: clone} do
      HalC2.Test.Env.put_app(:review_sandbox_proxy, %{base: "http://127.0.0.1:8317", key: "k"})
      File.mkdir_p!(Path.join(checkout, "own"))
      File.write!(Path.join(checkout, "own/work.config.toml"), ~s(model_provider = "acme"))

      HalC2.Settings.update(
        &Map.put(&1, "providerInstances", %{
          "local" => %{
            "driver" => "codex",
            "environment" => [%{"name" => "CODEX_HOME", "value" => "own"}],
            "config" => %{"launchArgs" => "--profile work"}
          }
        })
      )

      assert {:error, message} =
               ReviewSandbox.open(%{
                 thread_id: "review-relative-#{System.unique_integer([:positive])}",
                 owner: "code-review",
                 driver: "codex",
                 instance: "local",
                 checkout: checkout,
                 clone: clone
               })

      assert message =~ "model provider acme"
    end

    test "reads a standalone instance's environment list and its launchArgs string" do
      {:ok, _} =
        HalC2.Settings.put(
          %{
            "providerInstances" => %{
              "plugin_cliproxyapi_codex" => %{
                "driver" => "codex",
                "config" => %{
                  "launchArgs" =>
                    "-c model_provider=cliproxyapi -c model_providers.cliproxyapi.base_url=http://127.0.0.1:8317/v1"
                },
                "environment" => [%{"name" => "OPENAI_API_KEY", "value" => "cpa-key"}]
              }
            }
          },
          elem(HalC2.Settings.get(), 1)
        )

      assert {:ok, %{base: "http://127.0.0.1:8317", key: "cpa-key"}} =
               ReviewSandbox.resolve_proxy("plugin_cliproxyapi_codex")

      # Without naming it, the enabled standalone instance is still found.
      assert {:ok, %{key: "cpa-key"}} = ReviewSandbox.resolve_proxy()
    end

    # Both tiers take this one upstream: their agents reach it only through the gateway.
    test "reads a standalone Claude instance, and the CLIProxyAPI takeover over it" do
      {:ok, _} =
        HalC2.Settings.put(
          %{
            "providerInstances" => %{
              "plugin_cliproxyapi_claude" => %{
                "driver" => "claudeAgent",
                "environment" => [
                  %{"name" => "ANTHROPIC_BASE_URL", "value" => "http://127.0.0.1:8317"},
                  %{"name" => "ANTHROPIC_AUTH_TOKEN", "value" => "cpa-key"}
                ]
              }
            }
          },
          elem(HalC2.Settings.get(), 1)
        )

      assert {:ok, %{base: "http://127.0.0.1:8317", key: "cpa-key"}} =
               ReviewSandbox.resolve_proxy("plugin_cliproxyapi_claude")

      start_supervised!(HalC2.Plugins.ProviderRoutes)

      route = %{
        "env" => %{
          "ANTHROPIC_BASE_URL" => "http://127.0.0.1:9317/v1",
          "ANTHROPIC_AUTH_TOKEN" => "route-key"
        }
      }

      # The running plugin's takeover of local Claude wins over the saved instance.
      assert {:ok, %{"routed" => ["claudeAgent"]}, _} =
               HalC2.Plugins.ProviderRoutes.put("cliproxyapi", %{"claudeAgent" => route})

      for instance <- ["claudeAgent", "plugin_cliproxyapi_claude"] do
        assert {:ok, %{base: "http://127.0.0.1:9317", key: "route-key"}} =
                 ReviewSandbox.resolve_proxy(instance)
      end
    end
  end

  describe "host-side isolation catches" do
    test "ProjectEnvironment.for_turn/3 skips host .env loading for review_sandbox turns", %{
      checkout: checkout
    } do
      File.write!(Path.join(checkout, ".env"), "REVIEW_ENV_LEAK=should_not_load\n")

      env =
        HalC2.ProjectEnvironment.for_turn(
          %{
            project_id: "proj-review-env-test",
            cwd: checkout,
            review_sandbox: true,
            thread_id: "t-env"
          },
          []
        )

      refute List.keymember?(env, "REVIEW_ENV_LEAK", 0)
    end
  end
end

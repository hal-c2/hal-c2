defmodule HalC2.Test.BuiltInReview do
  @moduledoc """
  What the tests and scenarios of the built-in review sandbox (`HalC2.ReviewSandbox`,
  Bubblewrap on Linux) share: a stand-in CLIProxyAPI, a stand-in agent that tries what
  the sandbox must refuse (`fake_review_agent.py`), and programs run in the sandbox.
  """

  import ExUnit.Assertions
  import ExUnit.Callbacks
  import HalC2.Test.Shell, only: [sh: 1]

  alias HalC2.Subprocess
  alias HalC2.Test.Env

  @support __DIR__

  defmodule Upstream do
    @moduledoc """
    A stand-in CLIProxyAPI. It answers a call with the usage its body's `input` names, as
    the API of the call's path words it, and tells `test` of each call as
    `{:model_call, pid, %{path, authorization, body}}`. A call with `hold` waits for
    `:answer` sent to that pid; one with `parts` has begun its answer by then, and says
    its usage only at the end.
    """
    @behaviour Plug
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, opts) do
      {:ok, body, conn} = read_body(conn)
      body = JSON.decode!(body)

      if test = opts[:test] do
        call = %{
          path: conn.request_path,
          authorization: get_req_header(conn, "authorization"),
          body: body
        }

        send(test, {:model_call, self(), call})
      end

      usage = %{"input_tokens" => body["input"] || 0, "output_tokens" => 0}
      if body["parts"], do: parts(conn), else: whole(conn, body, usage)
    end

    defp whole(conn, body, usage) do
      if body["hold"], do: wait()

      answer =
        if conn.request_path =~ "generateContent",
          do: %{"usageMetadata" => %{"totalTokenCount" => usage["input_tokens"]}},
          else: %{"type" => "message", "usage" => usage}

      conn
      |> put_resp_content_type("application/json")
      |> send_resp(200, JSON.encode!(answer))
    end

    defp parts(conn) do
      conn = conn |> put_resp_content_type("text/event-stream") |> send_chunked(200)
      {:ok, conn} = chunk(conn, event("response.created", %{}))
      tokens = wait()
      usage = %{"input_tokens" => tokens, "output_tokens" => 0}
      {:ok, conn} = chunk(conn, event("response.completed", %{"usage" => usage}))
      conn
    end

    defp event(type, response),
      do: "event: #{type}\ndata: #{JSON.encode!(%{"type" => type, "response" => response})}\n\n"

    defp wait do
      receive do
        :answer -> 0
        {:answer, tokens} -> tokens
      after
        60_000 -> raise "the test never let this model call be answered"
      end
    end
  end

  @doc "Starts an `Upstream` that tells the calling test of its calls; its port."
  def upstream do
    options = [
      plug: {Upstream, test: self()},
      port: 0,
      ip: :loopback,
      startup_log: false,
      # A call still held as the test ends is let go of.
      thousand_island_options: [shutdown_timeout: 100]
    ]

    server = start_supervised!({Bandit, options}, id: {Upstream, make_ref()})
    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)
    port
  end

  @doc """
  The egress proxy's sockets in a folder of the test's own, short enough for a socket
  path. Call it before `HalC2.AgentSandbox.Proxy` starts.
  """
  def proxy_sockets do
    dir = Path.join(System.tmp_dir!(), "e#{rem(System.unique_integer([:positive]), 100_000)}")
    File.rm_rf!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    Env.put_app(:agent_sandbox_socket_dir, dir)
  end

  @doc """
  The Python interpreter itself: a version manager's shim reads the user's configuration,
  which the sandbox hides. Ask before `HOME` changes.
  """
  def python do
    {python, 0} = System.cmd("python3", ["-c", "import sys; print(sys.executable, end='')"])
    python
  end

  @doc "A host on this machine that greets whoever connects; its port."
  def host do
    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, ip: {127, 0, 0, 1}, active: false, reuseaddr: true])

    {:ok, port} = :inet.port(listener)

    serve = fn serve ->
      case :gen_tcp.accept(listener) do
        {:ok, socket} ->
          :gen_tcp.send(socket, "hello from the test host\n")
          :gen_tcp.close(socket)
          serve.(serve)

        _ ->
          :ok
      end
    end

    pid = spawn(fn -> serve.(serve) end)
    :ok = :gen_tcp.controlling_process(listener, pid)
    on_exit(fn -> Process.exit(pid, :kill) end)
    port
  end

  @doc """
  A command that is `fake_review_agent.py` in a review's sandbox and `outside` (a command,
  or nil for a program that says nothing) anywhere else, where the MC asks its CLI for its
  version and models. It is `name` in `dir`, a folder of its own, as the sandbox shows the
  whole folder of the program it runs. `asked` is what the stand-in tries there
  (`asked.json`, which `ask/2` changes); `more` are files of `test/support` it needs too.
  """
  def stand_in(dir, name, asked, outside, more \\ []) do
    File.mkdir_p!(dir)

    for file <- ["fake_review_agent.py" | more],
        do: File.cp!(Path.join(@support, file), Path.join(dir, file))

    ask(dir, asked)
    path = Path.join(dir, name)
    python = python()

    otherwise =
      if outside, do: "exec #{Enum.map_join(outside, " ", &sh/1)} \"$@\"", else: "exit 0"

    File.write!(path, """
    #!/bin/sh
    if [ -d /run/hal-c2-egress ]; then
      exec #{sh(python)} -u #{sh(Path.join(dir, "fake_review_agent.py"))} start "$@"
    fi
    #{otherwise}
    """)

    File.chmod!(path, 0o755)
    path
  end

  @doc "Changes what the stand-in in `dir` tries when it is next started."
  def ask(dir, asked) do
    path = Path.join(dir, "asked.json")

    before =
      case File.read(path) do
        {:ok, text} ->
          JSON.decode!(text)

        _ ->
          %{
            "secret" => "nothing-holds-this",
            "home_variable" => "CODEX_HOME",
            "api" => "codex",
            "paths" => [],
            "variables" => [],
            "ports" => [],
            "hosts" => [],
            "call" => %{}
          }
      end

    File.write!(path, JSON.encode!(Map.merge(before, asked)))
  end

  @doc "Starts `argv` as the agent of the review whose sandbox is `spec` would."
  def start(spec, argv, opts \\ []) do
    opts = Keyword.merge([contain: spec, cd: spec.workspace, stderr_tail: true], opts)
    Subprocess.start(argv, opts)
  end

  @doc "`start/3` of the stand-in in `dir` in a mode of its own (`fake_review_agent.py`)."
  def start_mode(spec, dir, mode, opts \\ []),
    do: start(spec, [python(), "-u", Path.join(dir, "fake_review_agent.py") | mode], opts)

  @doc "What the shell `script` printed, run in the sandbox `spec`."
  def run(spec, script) do
    {:ok, sub} = start(spec, ["/bin/sh", "-c", script])
    collect(sub)
  end

  @doc "All a sandboxed program printed, its errors last, once it has ended."
  def collect(sub, acc \\ [])

  def collect(%Subprocess{reader: reader} = sub, acc) do
    receive do
      {:subprocess_lines, ^reader, lines} ->
        Subprocess.ack(sub)
        collect(sub, acc ++ lines)

      {:subprocess_eof, ^reader} ->
        Enum.join(acc ++ [Subprocess.stderr_tail(sub)], "\n")
    after
      2 * HalC2.Test.Wait.ms() ->
        flunk("the sandboxed agent did not finish: #{Enum.join(acc, "\n")}")
    end
  end

  @doc """
  Sends `{:review_stopped, thread_id, metadata}` here for each receipt of that review's
  sandbox being stopped.
  """
  def stopped_receipts(thread_id) do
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

  @doc "Writes a file of `bytes` into `dir`, which no filesystem stores in less."
  def fill(dir, bytes \\ 1_000_000) do
    File.mkdir_p!(dir)
    name = "filled-#{System.unique_integer([:positive])}"
    File.write!(Path.join(dir, name), :crypto.strong_rand_bytes(bytes))
  end
end

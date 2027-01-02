defmodule HalC2.LoginShell.RefreshTest do
  use ExUnit.Case, async: false

  import HalC2.Test.Shell, only: [sh: 1]

  alias HalC2.LoginShell.Refresh

  @moduletag :tmp_dir
  @variable "HAL_C2_TEST_LOGIN_PATH"

  setup %{tmp_dir: dir} do
    shell = System.get_env("SHELL")

    on_exit(fn ->
      if shell, do: System.put_env("SHELL", shell), else: System.delete_env("SHELL")
      System.delete_env(@variable)
      Application.put_env(:hal_c2, :login_shell, false)
      Application.delete_env(:hal_c2, :login_shell_timeout)
    end)

    # Many machines' PATH names a folder twice; a failed read must not tidy it up.
    HalC2.Test.Env.put_system("PATH", System.get_env("PATH") <> ":/usr/bin:/usr/bin")
    Application.put_env(:hal_c2, :login_shell, true)
    server = start_supervised!({Refresh, name: :login_shell_refresh_test, variable: @variable})
    System.put_env(@variable, "/keep")
    %{server: server, runs: Path.join(dir, "runs")}
  end

  # A login shell that records it ran, then does `body`.
  defp shell(%{tmp_dir: dir, runs: runs}, body) do
    path = Path.join(dir, "sh")
    File.write!(path, "#!/bin/sh\necho run >> #{sh(runs)}\n" <> body)
    File.chmod!(path, 0o755)
    System.put_env("SHELL", path)
  end

  @answers ~S(PATH=/login/bin:$PATH; export PATH; exec /bin/sh -c "$2") <> "\n"

  # The shell's PATH leads (its own folder first), the MC's folder is kept at the end.
  defp assert_login_first do
    folders = String.split(System.get_env(@variable), ":")
    assert {"/login/bin", "/keep"} == {hd(folders), List.last(folders)}
  end

  test "the login shell's folders go ahead of the MC's", context do
    shell(context, @answers)
    assert Refresh.refresh(context.server) == :ok
    assert_login_first()
  end

  test "a shell that fails or prints junk leaves PATH as it was", context do
    for body <- ["exit 1\n", "echo welcome to my profile\n"] do
      shell(context, body)
      assert Refresh.refresh(context.server) == :ok
      assert System.get_env(@variable) == "/keep"
    end
  end

  test "a shell that hangs is asked once and leaves PATH as it was", context do
    Application.put_env(:hal_c2, :login_shell_timeout, 500)
    shell(context, "exec sleep 60\n")
    assert Refresh.refresh(context.server) == :ok
    assert System.get_env(@variable) == "/keep"
    assert File.read!(context.runs) == "run\n"
  end

  test "on Windows the folders keep their drive letters" do
    HalC2.Test.Env.put_app(:os_type, {:win32, :nt})
    read = fn -> ~S(C:\tools;D:\new) end

    server =
      start_supervised!(
        {Refresh, name: :login_shell_windows_test, variable: @variable, read: read},
        id: :windows
      )

    System.put_env(@variable, ~S(C:\release;C:\tools))
    assert Refresh.refresh(server) == :ok
    assert System.get_env(@variable) == ~S(C:\tools;D:\new;C:\release)
  end

  test "rescans at once read the shell once", context do
    gate = Path.join(context.tmp_dir, "gate")
    shell(context, "while [ ! -e #{sh(gate)} ]; do sleep 0.05; done\n" <> @answers)

    requests = for _ <- 1..2, do: :gen_server.send_request(context.server, :refresh)
    # Both calls are handled once this one is.
    _ = :sys.get_state(context.server)
    File.touch!(gate)

    for request <- requests,
        do: assert({:reply, :ok} = :gen_server.wait_response(request, 10_000))

    assert File.read!(context.runs) == "run\n"
    assert_login_first()
  end

  test "an upgrade replaces a read fun of the old code with the default" do
    assert {:ok, %{read: nil}} = Refresh.code_change(nil, %{read: fn -> nil end}, [])
  end
end

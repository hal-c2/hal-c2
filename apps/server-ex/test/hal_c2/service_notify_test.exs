defmodule HalC2.Service.NotifyTest do
  # NOTIFY_SOCKET and the claimed socket are the node's.
  use ExUnit.Case, async: false

  alias HalC2.Service.Notify

  setup do
    previous = System.get_env("NOTIFY_SOCKET")

    on_exit(fn ->
      Notify.forget()
      if previous, do: System.put_env("NOTIFY_SOCKET", previous)
    end)
  end

  defp listen(address) do
    {:ok, socket} = :socket.open(:local, :dgram)
    :ok = :socket.bind(socket, %{family: :local, path: address})
    socket
  end

  test "messages reach the unit's socket, which nothing the MC starts inherits" do
    path = Path.join(System.tmp_dir!(), "notify-#{System.unique_integer([:positive])}.sock")
    on_exit(fn -> File.rm(path) end)
    socket = listen(path)
    System.put_env("NOTIFY_SOCKET", path)

    :ok = Notify.claim()
    assert System.get_env("NOTIFY_SOCKET") == nil
    assert {"", 0} = System.cmd("sh", ["-c", "printf %s \"${NOTIFY_SOCKET:-}\""])

    :ok = Notify.status("Waiting")
    :ok = Notify.ready()
    assert :socket.recv(socket, 0, 2_000) == {:ok, "STATUS=Waiting"}
    assert :socket.recv(socket, 0, 2_000) == {:ok, "READY=1"}
  end

  # systemd's own socket is often one in the abstract namespace, written `@name`.
  @tag skip: not match?({:unix, :linux}, :os.type()) && "abstract sockets are Linux's"
  test "a socket in the abstract namespace is reached too" do
    name = "halc2-notify-#{System.unique_integer([:positive])}"
    socket = listen(<<0, name::binary>>)
    System.put_env("NOTIFY_SOCKET", "@" <> name)

    :ok = Notify.claim()
    :ok = Notify.ready()
    assert :socket.recv(socket, 0, 2_000) == {:ok, "READY=1"}
  end

  test "without a unit's socket, or with one that is gone, messages are dropped" do
    System.delete_env("NOTIFY_SOCKET")
    :ok = Notify.claim()
    assert Notify.ready() == :ok

    System.put_env("NOTIFY_SOCKET", Path.join(System.tmp_dir!(), "no-such-notify.sock"))
    :ok = Notify.claim()
    assert Notify.ready() == :ok
  end
end

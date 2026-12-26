defmodule HalC2.Workspace.NetworkPathTest do
  use ExUnit.Case, async: false

  import HalC2.Test.Env, only: [put_app: 2]

  alias HalC2.Workspace.NetworkPath

  @share [
    ~S(\\host\share\cat.jpg),
    "//host/share/cat.jpg",
    ~S(/\host\share\cat.jpg),
    ~S(\/host/share/cat.jpg),
    ~S(\\?\UNC\host\share\cat.jpg),
    ~S(//?/UNC/host/share/cat.jpg),
    ~S(\??\UNC\host\share\cat.jpg)
  ]

  test "on Windows any two leading separators name another machine" do
    put_app(:os_type, {:win32, :nt})
    for path <- @share, do: assert(NetworkPath.network?(path), path)

    for path <- [~S(C:\work\shop), "/work/shop", "src//cart.ts", ~S(\work), "~/cat.jpg", "/", ""],
        do: refute(NetworkPath.network?(path), path)
  end

  test "a network path is allowed in a root on the same share alone" do
    put_app(:os_type, {:win32, :nt})
    root = ~S(\\build-box\share\shop)

    for path <- [
          root,
          ~S(\\build-box\share\shop\src\cart.ts),
          "//BUILD-BOX/Share/shop/src/cart.ts"
        ],
        do: assert(NetworkPath.allowed?(path, [nil, root]), path)

    for path <- [
          ~S(\\build-box\share\shopping\cart.ts),
          ~S(\\build-box\share\shop\..\private\cart.ts),
          ~S(\\attacker.test\build-box\share\shop\cart.ts) | @share
        ],
        do: refute(NetworkPath.allowed?(path, [nil, root]), path)

    # A project on this machine's own disk makes no share its own, not even one that
    # has its names.
    refute NetworkPath.allowed?("//work/shop/cart.ts", ["/work/shop"])
    assert NetworkPath.allowed?("/anywhere/cat.jpg", ["/work/shop"])
  end

  test "elsewhere these are ordinary paths" do
    put_app(:os_type, {:unix, :linux})
    for path <- @share, do: assert(NetworkPath.allowed?(path, []), path)
  end
end

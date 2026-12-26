defmodule HalC2.RepositoryKeyTest do
  use ExUnit.Case, async: true

  alias HalC2.RepositoryKey

  # The desktop's copy of the rule (apps/desktop/shell/src/repository_key.rs) reads the
  # same table, so an address added here holds for both.
  @table "../fixtures/repository_keys.json"
         |> Path.expand(__DIR__)
         |> File.read!()
         |> JSON.decode!()
  @external_resource Path.expand("../fixtures/repository_keys.json", __DIR__)

  for %{"why" => why, "key" => key, "addresses" => addresses} <- @table["same"] do
    test "#{why}: #{key}" do
      for address <- unquote(addresses),
          do: assert({address, RepositoryKey.of(address)} == {address, unquote(key)})
    end
  end

  test "path/1 has one spelling, and spells it the same again" do
    for %{"path" => path, "key" => key} <- @table["paths"] do
      assert {path, RepositoryKey.path(path)} == {path, key}
      assert {key, RepositoryKey.path(key)} == {key, key}
    end
  end

  test "a host's name goes back into an address with an IPv6 host's brackets" do
    for {host, name, address} <- [
          {"Git.Local:3000", "git.local", "git.local"},
          {"github.com", "github.com", "github.com"},
          {"[2001:DB8::1]:3000", "2001:db8::1", "[2001:db8::1]"},
          {"[::1]", "::1", "[::1]"},
          {"2001:db8:0:0:0:0:0:1", "2001:db8::1", "[2001:db8::1]"},
          {"", "", ""}
        ] do
      assert RepositoryKey.host_name(host) == name
      assert RepositoryKey.url_host(name) == address
    end

    # A host with its port is an address already.
    for host <- ["git.local:3000", "[2001:db8::1]:3000"],
        do: assert(RepositoryKey.url_host(host) == host)
  end

  test "parts/1 keeps the path as it is written" do
    for %{"address" => address, "host" => host, "path" => path} <- @table["parts"],
        do: assert({address, RepositoryKey.parts(address)} == {address, host && {host, path}})
  end
end

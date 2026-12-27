defmodule HalC2.Acp.OpenCode.ServerTest do
  use ExUnit.Case, async: true

  alias HalC2.Acp.OpenCode.Server
  alias HalC2.Test.FakeHttp

  test "only this machine's own addresses are local" do
    for url <- [
          "http://localhost:4096",
          " https://LOCALHOST/ ",
          "http://127.0.0.1:4096",
          "http://127.4.5.6",
          "http://[::1]:4096"
        ],
        do: assert(Server.local?(url), url)

    for url <- [
          "http://127.example.com",
          "http://192.168.1.4:4096",
          "http://localhost.example.com",
          "http://[::2]:4096",
          "ftp://localhost",
          "localhost:4096",
          "",
          nil
        ],
        do: refute(Server.local?(url), inspect(url))
  end

  test "the version is read from an OpenCode 1 and an OpenCode 2 server, with its password" do
    health = %{"healthy" => true, "version" => "1.14.19"}
    {url, log} = FakeHttp.start(%{"/global/health" => {200, health}})
    assert Server.version(url <> "/", "secret") == "1.14.19"

    assert Enum.all?(
             FakeHttp.requests(log),
             &(&1["authorization"] == "Basic " <> Base.encode64("opencode:secret"))
           )

    {url, _log} = FakeHttp.start(%{"/api/info" => {200, %{"version" => "2.2.0", "pid" => 7}}})
    assert Server.version(url, nil) == "2.2.0"
  end

  test "a server that does not say its version has none" do
    for reply <- [
          {200, %{"healthy" => false, "version" => "1.14.19"}},
          {200, %{"healthy" => true, "version" => "latest"}},
          {200, ["a page"]},
          {401, %{}}
        ] do
      {url, _log} = FakeHttp.start(%{"/global/health" => reply})
      assert Server.version(url, nil) == nil
    end
  end
end

defmodule HalC2.ProviderUsageLimits.OpencodeTest do
  @moduledoc "Which of the keys OpenCode stored its Go usage is read with (upstream #26165)."
  use ExUnit.Case, async: false

  alias HalC2.Test.{Env, FakeHttp, OpencodeDatabase}

  import OpencodeDatabase, only: [key: 1]

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    Env.put_app(:home, dir)

    for name <- ~w(OPENCODE_API_KEY OPENCODE_DB OPENCODE_AUTH_CONTENT),
        do: Env.delete_system(name)

    start_supervised!(HalC2.Settings)
    data = Path.join(dir, "data")
    File.mkdir_p!(Path.join(data, "opencode"))
    %{data: data}
  end

  defp auth_json(data, key) do
    auth = %{"opencode-go" => %{"type" => "api", "key" => key}}
    File.write!(Path.join(data, "opencode/auth.json"), JSON.encode!(auth))
  end

  # The keys the usage was asked with, in order, and what came of it, when only `good` is one.
  defp read(data, good, environment \\ []) do
    usage =
      Map.new(~w(rolling weekly monthly), fn window ->
        {window, %{"percent" => 10, "resetsAt" => "2026-10-01T00:00:00Z"}}
      end)

    {url, log} =
      FakeHttp.start(%{
        "/usage" => fn conn ->
          if Plug.Conn.get_req_header(conn, "authorization") == ["Bearer " <> good],
            do: {200, %{"usage" => usage}},
            else: {401, %{}}
        end
      })

    Env.put_app(:opencode_go_usage_url, url <> "/usage")

    environment =
      for {name, value} <- [{"XDG_DATA_HOME", data} | environment],
          do: %{"name" => name, "value" => value}

    {_settings, version} = HalC2.Settings.get()

    {:ok, _} =
      HalC2.Settings.put(
        %{
          "providerInstances" => %{
            "opencode" => %{
              "driver" => "opencode",
              "enabled" => true,
              "environment" => environment
            }
          }
        },
        version
      )

    limits = HalC2.ProviderUsageLimits.Acp.probe("opencode", "2026-09-26T00:00:00Z")
    {for(%{"authorization" => "Bearer " <> key} <- FakeHttp.requests(log), do: key), limits}
  end

  test "a key replaced in OpenCode 2 is read with, not the one it imported", %{data: data} do
    auth_json(data, "old")

    OpencodeDatabase.write(data, [
      {"opencode-go", key("new"), 1},
      {"opencode-go", key("old"), 0}
    ])

    assert {["new"], %{"windows" => [_, _, _]}} = read(data, "new")
  end

  test "of keys from before OpenCode kept which is in use, the newest is", %{data: data} do
    OpencodeDatabase.write(data, [
      {"opencode-go", key("old"), nil},
      {"opencode-go", key("new"), nil}
    ])

    assert {["new"], %{"windows" => [_, _, _]}} = read(data, "new")
  end

  test "a stored key that is refused gives way to auth.json's", %{data: data} do
    auth_json(data, "file")
    OpencodeDatabase.write(data, [{"opencode-go", key("stored"), 1}])
    assert {["stored", "file"], %{"windows" => [_, _, _]}} = read(data, "file")
  end

  test "an account signed in without a key is not another account's key", %{data: data} do
    OpencodeDatabase.write(data, [
      {"opencode-go", key("other"), 0},
      {"opencode-go", %{"type" => "oauth", "access" => "a"}, 1}
    ])

    assert {[], %{"unavailable" => %{"reason" => "unsupported"}}} = read(data, "other")
  end

  test "credentials given inline stand in for the stored ones", %{data: data} do
    OpencodeDatabase.write(data, [{"opencode-go", key("stored"), 1}])
    inline = JSON.encode!(%{"opencode-go" => %{"type" => "api", "key" => "inline"}})
    assert {["inline"], _} = read(data, "inline", [{"OPENCODE_AUTH_CONTENT", inline}])
  end

  test "a database without accounts, or that is none, leaves auth.json's key", %{data: data} do
    auth_json(data, "file")
    file = Path.join(data, "opencode/opencode.db")

    {:ok, db} = Exqlite.Sqlite3.open(file)
    :ok = Exqlite.Sqlite3.execute(db, "CREATE TABLE session (id text)")
    :ok = Exqlite.Sqlite3.close(db)
    assert {["file"], %{"windows" => [_, _, _]}} = read(data, "file")

    File.write!(file, "not a database at all")
    assert {["file"], %{"windows" => [_, _, _]}} = read(data, "file")
    assert File.read!(file) == "not a database at all"
  end
end

Code.require_file("../../../../plugins/browser-import/mc/sqlite.ex", __DIR__)
Code.require_file("../../../../plugins/browser-import/mc/sources.ex", __DIR__)
Code.require_file("../../../../plugins/browser-import/mc/firefox.ex", __DIR__)

defmodule HalC2.BrowserImportSourcesTest do
  @moduledoc """
  The Browser import plugin's reading half (`plugins/browser-import/mc`):
  finding browsers and their profiles under a home, and reading a
  Firefox-family store. The plugin whole, as a user runs it, goes through
  `features/plugins/browser-import.feature`.
  """
  use ExUnit.Case, async: true

  alias Exqlite.Sqlite3
  alias HalC2Plugins.BrowserImport.{Firefox, Sources}

  @moduletag :tmp_dir

  test "chromium profiles come from Local State, and only with a cookie store",
       %{tmp_dir: home} do
    root = Path.join([home, ".config/google-chrome"])
    File.mkdir_p!(Path.join([root, "Default"]))
    File.mkdir_p!(Path.join([root, "Profile 1"]))
    File.write!(Path.join([root, "Default/Cookies"]), "")

    File.write!(
      Path.join(root, "Local State"),
      JSON.encode!(%{
        "profile" => %{
          "info_cache" => %{
            "Default" => %{"name" => "Personal"},
            "Profile 1" => %{"name" => "Work"}
          }
        }
      })
    )

    chrome = find(Sources.sources(home, :linux), "chrome")
    assert [%{"directory" => "Default", "name" => "Personal"}] = chrome["profiles"]
    refute Map.has_key?(chrome, "unavailable")
  end

  test "chromium folders are scanned when Local State is missing", %{tmp_dir: home} do
    root = Path.join([home, ".config/google-chrome/Profile 1/Network"])
    File.mkdir_p!(root)
    File.write!(Path.join(root, "Cookies"), "")

    chrome = find(Sources.sources(home, :linux), "chrome")
    assert [%{"directory" => "Profile 1", "name" => "Profile 1"}] = chrome["profiles"]
  end

  test "a chromium folder with no cookie store is not installed", %{tmp_dir: home} do
    File.mkdir_p!(Path.join([home, ".config/microsoft-edge/Default"]))

    assert find(Sources.sources(home, :linux), "edge")["unavailable"] == "notInstalled"
  end

  test "firefox profiles that hold no cookies are not offered", %{tmp_dir: home} do
    root = Path.join([home, ".mozilla/firefox"])
    File.mkdir_p!(Path.join(root, "a.default"))
    File.mkdir_p!(Path.join(root, "b.spare"))
    make_store(Path.join([root, "a.default/cookies.sqlite"]), [])

    File.write!(Path.join(root, "profiles.ini"), """
    [Profile0]
    Name=default
    IsRelative=1
    Path=a.default

    [Profile1]
    Name=spare
    IsRelative=1
    Path=b.spare
    """)

    firefox = find(Sources.sources(home, :linux), "firefox")
    assert [%{"name" => "default", "cookieCount" => 0}] = firefox["profiles"]
  end

  test "a zen profile under both of its linux folders is offered once", %{tmp_dir: home} do
    dir = Path.join([home, ".config/zen/p.default"])
    File.mkdir_p!(dir)
    make_store(Path.join(dir, "cookies.sqlite"), [])

    File.write!(Path.join([home, ".config/zen/profiles.ini"]), """
    [Profile0]
    Name=default
    IsRelative=1
    Path=p.default
    """)

    File.ln_s!(Path.join(home, ".config/zen"), Path.join(home, ".zen"))

    zen = find(Sources.sources(home, :linux), "zen")
    assert [%{"name" => "default"}] = zen["profiles"]
  end

  test "a firefox profile outside the home is discovered and imported from",
       %{tmp_dir: tmp} do
    home = Path.join(tmp, "home")
    outside = Path.join(tmp, "elsewhere/p.default")
    File.mkdir_p!(outside)
    expiry = System.os_time(:second) + 86_400

    make_store(Path.join(outside, "cookies.sqlite"), [
      {"session", "value", ".example.com", "/", expiry, 1, 1, 1, ""}
    ])

    root = Path.join(home, ".mozilla/firefox")
    File.mkdir_p!(root)

    File.write!(Path.join(root, "profiles.ini"), """
    [Profile0]
    Name=default
    IsRelative=0
    Path=#{outside}
    """)

    firefox = find(Sources.sources(home, :linux), "firefox")

    assert [%{"directory" => directory, "name" => "default", "cookieCount" => 1}] =
             firefox["profiles"]

    assert directory == outside

    assert {:ok, %{family: :firefox, store: store}} =
             Sources.resolve(home, :linux, "firefox", directory)

    assert store == Path.join(outside, "cookies.sqlite")
    assert {:ok, [%{"name" => "session"}]} = Firefox.read(store)
  end

  test "reading a firefox store maps its cookies and leaves containers out",
       %{tmp_dir: home} do
    store = Path.join(home, "cookies.sqlite")
    expiry = System.os_time(:second) + 86_400

    make_store(store, [
      {"session", "value", ".example.com", "/", expiry, 1, 1, 1, ""},
      {"plain", "value", "host.example", "/p", 0, 0, 0, 0, ""},
      {"boxed", "value", ".example.com", "/", expiry, 1, 0, 2, "^userContextId=1"}
    ])

    assert {:ok, [session, plain]} = Firefox.read(store)

    assert %{
             "name" => "session",
             "domain" => ".example.com",
             "hostOnly" => false,
             "secure" => true,
             "httpOnly" => true,
             "sameSite" => "lax"
           } = session

    assert session["expiresAt"] =~ "T"

    assert %{"name" => "plain", "hostOnly" => true, "path" => "/p"} = plain
    refute Map.has_key?(plain, "sameSite")
    refute Map.has_key?(plain, "expiresAt")
  end

  test "a cookie with an out-of-range expiry reads as a session cookie",
       %{tmp_dir: home} do
    store = Path.join(home, "cookies.sqlite")
    expiry = System.os_time(:second) + 86_400

    make_store(store, [
      {"session", "value", ".example.com", "/", expiry, 1, 1, 1, ""},
      {"corrupt", "value", ".example.com", "/", 999_999_999_999_999, 1, 1, 1, ""}
    ])

    assert {:ok, [session, corrupt]} = Firefox.read(store)
    assert session["expiresAt"] =~ "T"
    assert %{"name" => "corrupt"} = corrupt
    refute Map.has_key?(corrupt, "expiresAt")
  end

  test "a store that is not a cookie database cannot be read", %{tmp_dir: home} do
    store = Path.join(home, "cookies.sqlite")
    File.write!(store, "not a database")
    assert Firefox.read(store) == {:error, :read_failed}
  end

  test "resolving a profile discovery never listed reads nothing", %{tmp_dir: home} do
    assert Sources.resolve(home, :linux, "chrome", "../../etc") == {:error, :unknown_source}
    assert Sources.resolve(home, :linux, "nope", "Default") == {:error, :unknown_source}
  end

  defp find(sources, id), do: Enum.find(sources, &(&1["id"] == id))

  defp make_store(path, rows) do
    {:ok, db} = Sqlite3.open(path)

    :ok =
      Sqlite3.execute(
        db,
        "CREATE TABLE moz_cookies (name TEXT, value TEXT, host TEXT, path TEXT, expiry INTEGER, isSecure INTEGER, isHttpOnly INTEGER, sameSite INTEGER, originAttributes TEXT)"
      )

    for {name, value, host, path, expiry, secure, http_only, same_site, attributes} <- rows do
      {:ok, stmt} =
        Sqlite3.prepare(
          db,
          "INSERT INTO moz_cookies VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)"
        )

      :ok =
        Sqlite3.bind(stmt, [
          name,
          value,
          host,
          path,
          expiry,
          secure,
          http_only,
          same_site,
          attributes
        ])

      :done = Sqlite3.step(db, stmt)
      Sqlite3.release(db, stmt)
    end

    Sqlite3.close(db)
  end
end

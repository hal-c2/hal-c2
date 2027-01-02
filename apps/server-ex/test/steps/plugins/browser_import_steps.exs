defmodule HalC2.Steps.Plugins.BrowserImport do
  @moduledoc """
  Steps for `features/plugins/browser-import.feature`, against the real
  package in `plugins/browser-import`, copied into the MC's plugins directory
  as a user would install it. The browsers are a fixture home the scenario
  builds (a `profiles.ini` and a `cookies.sqlite` in Firefox's shape), and
  the imports write into a profile the settings hold; the checks read the
  jar as core does.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias Exqlite.Sqlite3
  alias HalC2.Steps.Plugins.Fixtures
  alias HalC2.Test.Mc.World

  @id "browser-import"
  @package Path.expand("../../../../../plugins/browser-import", __DIR__)
  @work %{"id" => "profile-work", "name" => "Work", "kind" => "persistent"}

  # --- the machine -------------------------------------------------------------------

  step "Firefox is installed on the MC's machine with the profile {string} holding cookies",
       %{args: [profile]} = context do
    context
    |> firefox_home([cookie("session", "value", ".example.com")], profile)
    |> install()
  end

  step("Chrome is not installed", context, do: context)

  step "Firefox is installed on the MC's machine with a secure cookie {string} for {string}",
       %{args: [name, host]} = context do
    context
    |> firefox_home([cookie(name, "s3cr3t-value", host)])
    |> install()
  end

  step "Firefox holds a cookie of the default container and one of a container", context do
    mine = cookie("mine", "value", ".example.com")
    other = cookie("other", "value", ".example.com") |> Map.put("attributes", "^userContextId=2")

    context
    |> firefox_home([mine, other])
    |> install()
  end

  step "the browser profile {string}", %{args: [_name]} = context do
    context = Fixtures.ensure(context)

    write(context, fn settings ->
      settings
      |> Map.put("browserProfiles", [@work])
      |> Map.put("browserDefaultProfileId", @work["id"])
    end)
  end

  step "the browser profile {string} with cookies", %{args: [name]} = context do
    context = step_profile(context, name)

    {:ok, _} =
      HalC2.BrowserProfiles.put_cookies(@work["id"], [
        %{"name" => "session", "value" => "value", "domain" => ".example.com", "path" => "/"}
      ])

    context
  end

  step "the MC is upgraded to the version where importing is the plugin's", context do
    # The checkout's bundled packages are the repository's, browser-import
    # among them; a start with them is the upgrade.
    Fixtures.rescan(Fixtures.ensure(context))
  end

  step "the Browser import plugin is listed as bundled and off", context do
    assert %{"source" => "bundled", "bundled" => true, "status" => "disabled"} =
             Fixtures.entry(@id)

    context
  end

  # --- asking the plugin --------------------------------------------------------------

  step "the plugin is asked which browsers can be imported from", context do
    {reply, context} =
      World.call(context, "plugins.call", %{"id" => @id, "method" => "sources", "input" => %{}})

    Map.put(context, :reply, reply)
  end

  step "the plugin imports Firefox's cookies into {string}", %{args: [profile]} = context do
    {reply, context} =
      World.call(context, "plugins.call", %{
        "id" => @id,
        "method" => "import",
        "input" => %{
          "sourceId" => "firefox",
          "sourceProfileDirectory" => context.firefox_profile,
          "targetProfileId" => profile_id(profile)
        }
      })

    Map.put(context, :reply, reply)
  end

  step "the plugin imports cookies from {string} into {string}",
       %{args: [source, profile]} = context do
    context = if context[:installed], do: context, else: install(context)

    {reply, context} =
      World.call(context, "plugins.call", %{
        "id" => @id,
        "method" => "import",
        "input" => %{
          "sourceId" => source,
          "sourceProfileDirectory" => "Default",
          "targetProfileId" => profile_id(profile)
        }
      })

    Map.put(context, :reply, reply)
  end

  # --- what it answers -----------------------------------------------------------------

  step "Firefox is offered with its profile {string}", %{args: [profile]} = context do
    assert {:ok, %{"sources" => sources}} = context.reply
    firefox = Enum.find(sources, &(&1["id"] == "firefox"))
    assert firefox["unavailable"] == nil
    assert Enum.map(firefox["profiles"], & &1["name"]) == [profile]
    context
  end

  step "Chrome is not offered", context do
    assert {:ok, %{"sources" => sources}} = context.reply
    assert Enum.find(sources, &(&1["id"] == "chrome"))["unavailable"] == "notInstalled"
    context
  end

  step "it reports {int} cookie imported and none skipped", %{args: [count]} = context do
    assert {:ok, %{"imported" => ^count, "skipped" => 0}} = context.reply
    context
  end

  step "it reports that browser is no longer available to import from", context do
    assert {:error, message, _detail} = context.reply
    assert message =~ "That browser is no longer available to import from."
    context
  end

  # --- what holds ---------------------------------------------------------------------

  step "the profile {string} holds that cookie", %{args: [profile]} = context do
    assert [%{"name" => "session", "domain" => ".example.com", "secure" => true}] =
             HalC2.BrowserProfiles.cookies(profile_id(profile))

    context
  end

  step "the profile {string} holds only the default container's cookie",
       %{args: [profile]} = context do
    assert [%{"name" => "mine"}] = HalC2.BrowserProfiles.cookies(profile_id(profile))
    context
  end

  step "Firefox's own cookie store is unchanged", context do
    assert File.read!(context.firefox_store) == context.firefox_before
    refute File.exists?(context.firefox_store <> "-journal")
    context
  end

  step "the profile {string} is still there with its cookies", %{args: [profile]} = context do
    assert profile_id(profile) in Enum.map(
             HalC2.BrowserProfiles.resolved(HalC2.Settings.settings()),
             & &1["id"]
           )

    assert [_one] = HalC2.BrowserProfiles.cookies(profile_id(profile))
    context
  end

  step "the Browser import plugin is off", context do
    context = Fixtures.ensure(context)
    assert Fixtures.entry(@id)["status"] != "running"
    context
  end

  # The desktop scenarios are not run here.
  step("the Browser import plugin is on", context, do: context)

  # --- helpers ---------------------------------------------------------------------------

  @doc "The plugin on, Firefox with a cookie on the machine, and a \"Work\" profile to put it in."
  def ready(context) do
    context
    |> step_profile("Work")
    |> firefox_home([cookie("session", "value", ".example.com")])
    |> install()
  end

  @doc "What the plugin answers `method`; `import` is of Firefox's cookies into \"Work\"."
  def ask(context, method) do
    World.call(context, "plugins.call", %{
      "id" => @id,
      "method" => method,
      "input" => %{
        "sourceId" => "firefox",
        "sourceProfileDirectory" => context.firefox_profile,
        "targetProfileId" => @work["id"]
      }
    })
  end

  @doc "The cookies the \"Work\" profile holds."
  def imported, do: HalC2.BrowserProfiles.cookies(@work["id"])

  defp step_profile(context, name) do
    context = Fixtures.ensure(context)
    _ = name

    write(context, fn settings ->
      settings
      |> Map.put("browserProfiles", [@work])
      |> Map.put("browserDefaultProfileId", @work["id"])
    end)
  end

  defp profile_id("Work"), do: @work["id"]
  defp profile_id(other), do: other

  defp cookie(name, value, host),
    do: %{"name" => name, "value" => value, "host" => host}

  defp firefox_home(context, cookies, profile_name \\ "default") do
    home = Path.join(context.mc.home, "user-home")
    root = Path.join([home, ".mozilla", "firefox"])
    profile_dir = Path.join(root, "abcd1234.default-release")
    File.mkdir_p!(profile_dir)

    File.write!(Path.join(root, "profiles.ini"), """
    [Profile0]
    Name=#{profile_name}
    IsRelative=1
    Path=abcd1234.default-release
    Default=1
    """)

    store = Path.join(profile_dir, "cookies.sqlite")
    make_store(store, cookies)
    look_under(home)

    context
    |> Map.put(:firefox_store, store)
    |> Map.put(:firefox_before, File.read!(store))
    |> Map.put(:firefox_profile, Path.relative_to(profile_dir, home))
  end

  defp make_store(path, cookies) do
    {:ok, db} = Sqlite3.open(path)

    :ok =
      Sqlite3.execute(db, """
      CREATE TABLE moz_cookies (
        id INTEGER PRIMARY KEY, originAttributes TEXT NOT NULL DEFAULT '',
        name TEXT, value TEXT, host TEXT, path TEXT, expiry INTEGER,
        lastAccessed INTEGER, creationTime INTEGER, isSecure INTEGER,
        isHttpOnly INTEGER, inBrowserElement INTEGER DEFAULT 0,
        sameSite INTEGER DEFAULT 0, rawSameSite INTEGER DEFAULT 0,
        schemeMap INTEGER DEFAULT 0)
      """)

    expiry = System.os_time(:second) + 86_400

    for cookie <- cookies do
      {:ok, stmt} =
        Sqlite3.prepare(
          db,
          "INSERT INTO moz_cookies (originAttributes, name, value, host, path, expiry, isSecure, isHttpOnly, sameSite) VALUES (?1, ?2, ?3, ?4, '/', ?5, 1, 1, 1)"
        )

      :ok =
        Sqlite3.bind(stmt, [
          cookie["attributes"] || "",
          cookie["name"],
          cookie["value"],
          cookie["host"],
          expiry
        ])

      :done = Sqlite3.step(db, stmt)
      Sqlite3.release(db, stmt)
    end

    Sqlite3.close(db)
  end

  # `System.user_home!/0` reads the password database, not `$HOME`, so the
  # plugin is pointed at the fixture home by its documented config seam.
  defp look_under(home) do
    previous = Application.get_env(:hal_c2, :browser_import)
    Application.put_env(:hal_c2, :browser_import, home: home)

    ExUnit.Callbacks.on_exit(fn ->
      if previous,
        do: Application.put_env(:hal_c2, :browser_import, previous),
        else: Application.delete_env(:hal_c2, :browser_import)
    end)
  end

  defp install(context) do
    # A scenario with no browser of its own still scans an empty home, never
    # the developer's: discovery is read-only, but the answer would be theirs.
    unless context[:firefox_store] do
      home = Path.join(context.mc.home, "user-home")
      File.mkdir_p!(home)
      look_under(home)
    end

    dir = Path.join([context.mc.home, "plugins", @id])
    File.mkdir_p!(Path.dirname(dir))
    File.cp_r!(@package, dir)

    context = context |> Fixtures.ensure() |> Fixtures.rescan()

    {_, context} =
      World.call!(context, "plugins.enable", %{
        "id" => @id,
        "acceptPermissions" => ["browserProfiles:writeCookies"]
      })

    assert %{"status" => "running"} = Fixtures.entry(@id)
    Map.put(context, :installed, true)
  end

  defp write(context, fun) do
    {%{"settings" => settings, "version" => version}, context} =
      World.call!(context, "hal-c2.readSettings", %{})

    {_, context} =
      World.call!(context, "hal-c2.writeSettings", %{
        "settings" => fun.(settings),
        "version" => version
      })

    {_, context} = World.call!(context, "plugins.list", %{})
    context
  end
end

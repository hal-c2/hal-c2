defmodule HalC2.UpgradeTest do
  use ExUnit.Case, async: false

  alias HalC2.Upgrade
  alias HalC2.Upgrade.Source

  @moduletag :tmp_dir

  @manifest %{
    "version" => "2.0.0",
    "otpRelease" => "29",
    "erts" => "17.0.5",
    "platform" => "darwin-arm64",
    "applications" => %{"hal_c2" => "2.0.0", "kernel" => "11.0.3", "exqlite" => "0.41.0"},
    "code" => ["hal_c2"],
    "dependencies" => %{"exqlite" => "0.41.0"},
    "packages" => "p",
    "config" => "c"
  }

  setup %{tmp_dir: dir} do
    Application.put_env(:hal_c2, :home, dir)
    :ok
  end

  # A bundle whose only file is its release's upgrade manifest.
  defp bundle(dir, manifest) do
    root = Path.join(dir, "bundle")
    File.rm_rf!(root)
    rel = Path.join([root, "releases", manifest["version"]])
    File.mkdir_p!(rel)
    File.write!(Path.join(rel, "upgrade.json"), JSON.encode!(manifest))
    root
  end

  test "how the MC was installed is told from where its release is", %{tmp_dir: dir} do
    release = Path.join(HalC2.Paths.data_dir(), "release")
    File.mkdir_p!(release)
    link = Path.join(dir, "link")
    File.ln_s!(release, link)
    on_exit(fn -> Application.delete_env(:hal_c2, :release_root) end)

    assert Upgrade.installation() == "checkout"

    for {root, kind} <- [{release, "release"}, {link, "release"}, {dir, "unknown"}] do
      Application.put_env(:hal_c2, :release_root, root)
      assert Upgrade.installation() == kind
      assert HalC2.Environment.descriptor()["installation"] == kind
    end
  end

  test "this platform's release goes in place; another's code goes in place or restarts",
       %{tmp_dir: dir} do
    running = Map.merge(@manifest, %{"releaseUpgrades" => true, "platform" => Upgrade.platform()})

    assert {:in_place, :release} = Upgrade.plan(bundle(dir, running), running)

    for {change, reason} <- [
          {%{"otpRelease" => "30"}, "OTP changes"},
          {%{"vmArgs" => "+S 2"}, "the emulator's flags change"},
          {%{"releaseUpgrades" => false}, "the bundle predates release upgrades"}
        ] do
      assert {:restart, [^reason]} =
               Upgrade.plan(bundle(dir, Map.merge(running, change)), running)
    end

    assert {:restart, ["the running release predates release upgrades"]} =
             Upgrade.plan(bundle(dir, running), Map.delete(running, "releaseUpgrades"))

    # Another patch of Erlang, or another platform, built it: its own code goes in place
    # on the running release, unless the rest of the release changes too.
    elsewhere = Map.merge(running, %{"erts" => "17.0.6", "platform" => "elsewhere-x64"})
    assert {:in_place, :code} = Upgrade.plan(bundle(dir, elsewhere), running)

    dependency = Map.put(elsewhere, "dependencies", %{"exqlite" => "0.42.0"})
    assert {:restart, [reason]} = Upgrade.plan(bundle(dir, dependency), running)
    assert reason =~ "exqlite"

    assert {:restart, ["configuration changes"]} =
             Upgrade.plan(bundle(dir, Map.put(elsewhere, "config", "d")), running)

    assert {:restart, ["the running release has no upgrade manifest"]} =
             Upgrade.plan(bundle(dir, running), nil)
  end

  test "moving to an older version needs allowDowngrade", %{tmp_dir: dir} do
    System.put_env("RELEASE_ROOT", dir)
    :persistent_term.put({Upgrade, :version}, "1.2.0")

    on_exit(fn ->
      System.delete_env("RELEASE_ROOT")
      :persistent_term.erase({Upgrade, :version})
    end)

    start_supervised!(Upgrade)

    assert {:error, %{"reason" => reason}} = Upgrade.update(%{"targetVersion" => "1.1.0"})
    assert reason =~ "allowDowngrade"

    # A bundle on this machine (`--release`) moves back only with the operator's consent.
    bundle = Path.join(dir, "older.tar.gz")
    File.write!(bundle, "")
    assert {:error, %{"reason" => reason}} = Upgrade.update_from(bundle, "1.1.0")
    assert reason =~ "allowDowngrade"
    # Refused before any member is asked, so the bundle never reached the cache they
    # take it from.
    refute File.exists?(HalC2.Upgrade.Source.cache_dir("1.1.0"))
    assert {:error, %{"reason" => reason}} = Upgrade.update_from(bundle, "1.1.0", true)
    refute reason =~ "allowDowngrade"
  end

  # Whatever the bundle would do, refused before any of it is copied and, from a bundle
  # on this machine, before a member is asked.
  test "a version that cannot open this MC's store is not installed", %{tmp_dir: dir} do
    root = Path.join(dir, "release")
    release_fixture(root, "1.2.0")
    File.write!(Path.join([root, "releases", "start_erl.data"]), "16.0 1.2.0\n")
    System.put_env("RELEASE_ROOT", root)
    :persistent_term.put({Upgrade, :version}, "1.2.0")

    on_exit(fn ->
      System.delete_env("RELEASE_ROOT")
      :persistent_term.erase({Upgrade, :version})
    end)

    start_supervised!({HalC2.Store, path: HalC2.Store.home_path()})
    start_supervised!(Upgrade)
    :ok = HalC2.Store.put_meta("schema_version", "2")

    for {version, says} <- [{"1.3.0", %{"storeSchema" => 1}}, {"1.3.1", %{}}] do
      manifest = @manifest |> Map.merge(says) |> Map.put("version", version)
      archive = tarball(dir, version, manifest)

      assert {:error, %{"reason" => reason}} = Upgrade.update_from(archive, version)
      assert reason =~ "store schema version 2"
      assert reason =~ "#{version} reads up to version 1"
      assert {:error, %{"reason" => ^reason}} = Upgrade.update(%{"targetVersion" => version})
      refute File.exists?(Path.join([root, "releases", version]))
      assert File.read!(Path.join([root, "releases", "start_erl.data"])) == "16.0 1.2.0\n"
    end

    # One that reads it is refused for another reason, or not at all.
    archive =
      tarball(dir, "1.3.2", Map.merge(@manifest, %{"version" => "1.3.2", "storeSchema" => 2}))

    assert {:error, %{"reason" => reason}} = Upgrade.update_from(archive, "1.3.2")
    refute reason =~ "store schema"
  end

  test "an MC run from a checkout does not install versions" do
    start_supervised!(Upgrade)

    assert {:error, %{"_tag" => "ServerSelfUpdateError", "reason" => reason}} =
             Upgrade.update(%{"targetVersion" => "9.9.9"})

    assert reason =~ "mix hal_c2.upgrade"
    assert Upgrade.capability() == nil
  end

  # A caller waits for the update however long it takes (each stage bounds itself), and
  # still hears how it ended when the updater goes away under it.
  test "a caller waiting on an update is told when the updater goes away", %{tmp_dir: dir} do
    {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false])
    {:ok, port} = :inet.port(listen)
    System.put_env("RELEASE_ROOT", dir)
    Application.put_env(:hal_c2, :upgrade_url, "http://127.0.0.1:#{port}/{version}.tar.gz")
    Application.put_env(:hal_c2, :upgrade_download_idle_ms, 500)

    on_exit(fn ->
      System.delete_env("RELEASE_ROOT")
      Application.delete_env(:hal_c2, :upgrade_url)
      Application.delete_env(:hal_c2, :upgrade_download_idle_ms)
    end)

    start_supervised!(Upgrade)
    :ok = Upgrade.await_pruned()
    me = self()
    caller = Task.async(fn -> Upgrade.update(%{"targetVersion" => "9.9.9"}, me) end)
    assert_receive {:hal_c2_server_update, _, %{"stage" => "downloading"}}

    :ok = stop_supervised(Upgrade)

    assert {:error, %{"reason" => "The update stopped: " <> _}} = Task.await(caller)
    :gen_tcp.close(listen)
  end

  # The boot prune runs off the updater, so an update asked for while it runs must
  # wait for it: otherwise the prune can remove the target's cached bundle (and its
  # installed release) while `Source.fetch` is reading them.
  test "an update asked for during the boot prune waits for it before fetching",
       %{tmp_dir: dir} do
    root = Path.join(dir, "release")
    File.mkdir_p!(Path.join(root, "releases"))
    release_fixture(root, "1.1.0")
    release_fixture(root, "1.2.0")
    File.write!(Path.join([root, "releases", "start_erl.data"]), "16.0 1.2.0\n")

    {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false])
    {:ok, port} = :inet.port(listen)
    me = self()

    # The prune stops where it asks which processes run, before it removes
    # anything, until this test lets it go.
    Application.put_env(:hal_c2, :upgrade_processes, fn ->
      send(me, {:prune_blocked, self()})
      receive(do: (:release_prune -> {:ok, []}))
    end)

    System.put_env("RELEASE_ROOT", root)
    :persistent_term.put({Upgrade, :version}, "1.2.0")
    Application.put_env(:hal_c2, :upgrade_url, "http://127.0.0.1:#{port}/{version}.tar.gz")
    Application.put_env(:hal_c2, :upgrade_download_idle_ms, 200)

    on_exit(fn ->
      if pid = Process.whereis(HalC2.Upgrade.Prune), do: send(pid, :release_prune)
      System.delete_env("RELEASE_ROOT")
      :persistent_term.erase({Upgrade, :version})
      Application.delete_env(:hal_c2, :upgrade_processes)
      Application.delete_env(:hal_c2, :upgrade_url)
      Application.delete_env(:hal_c2, :upgrade_download_idle_ms)
    end)

    start_supervised!(Upgrade)
    assert_receive {:prune_blocked, prune_pid}

    caller =
      Task.async(fn ->
        Upgrade.update(%{"targetVersion" => "1.1.0", "allowDowngrade" => true}, me)
      end)

    refute_receive {:hal_c2_server_update, _, %{"stage" => "downloading"}}, 200
    assert File.dir?(Source.cache_dir("1.1.0"))

    send(prune_pid, :release_prune)
    assert_receive {:hal_c2_server_update, _, %{"stage" => "downloading"}}

    # The prune, finished first, took the cached bundle it had every right to
    # take; the update then looks for 1.1.0 at the URL, which never answers.
    assert {:error, %{"reason" => reason}} = Task.await(caller)
    assert reason =~ "1.1.0 is not available"
    refute File.exists?(Path.join(Source.cache_dir("1.1.0"), "bundle.tar.gz"))
    refute File.exists?(Path.join([root, "releases", "1.1.0"]))
    :gen_tcp.close(listen)
  end

  # `mix hal_c2.upgrade --release` puts the operator's bundle in the cache itself, so it
  # waits for the boot prune before that, or the prune takes the bundle it just put.
  test "an update from a local bundle during the boot prune keeps the bundle",
       %{tmp_dir: dir} do
    root = Path.join(dir, "release")
    File.mkdir_p!(Path.join(root, "releases"))
    release_fixture(root, "1.2.0")
    File.write!(Path.join([root, "releases", "start_erl.data"]), "16.0 1.2.0\n")
    archive = Path.join(dir, "1.3.0.tar.gz")
    File.write!(archive, "not a bundle")
    me = self()

    Application.put_env(:hal_c2, :upgrade_processes, fn ->
      send(me, {:prune_blocked, self()})
      receive(do: (:release_prune -> {:ok, []}))
    end)

    System.put_env("RELEASE_ROOT", root)
    :persistent_term.put({Upgrade, :version}, "1.2.0")

    on_exit(fn ->
      if pid = Process.whereis(HalC2.Upgrade.Prune), do: send(pid, :release_prune)
      System.delete_env("RELEASE_ROOT")
      :persistent_term.erase({Upgrade, :version})
      Application.delete_env(:hal_c2, :upgrade_processes)
    end)

    start_supervised!(Upgrade)
    assert_receive {:prune_blocked, prune_pid}
    prune_ref = Process.monitor(prune_pid)

    caller = Task.async(fn -> Upgrade.update_from(archive, "1.3.0") end)
    refute_receive {:DOWN, ^prune_ref, _, _, _}, 200
    refute File.exists?(Source.cache_dir("1.3.0"))

    send(prune_pid, :release_prune)
    assert_receive {:DOWN, ^prune_ref, _, _, _}
    Task.await(caller)
    assert File.dir?(Source.cache_dir("1.3.0"))
  end

  # Release `version` under `root`, with its cached bundle, every directory two
  # hours old so the boot prune's grace does not keep it.
  defp release_fixture(root, version) do
    rel = Path.join([root, "releases", version])
    File.mkdir_p!(rel)

    HalC2.Upgrade.Appup.write_term!(
      Path.join(rel, "hal_c2.rel"),
      {:release, {~c"hal_c2", String.to_charlist(version)}, {:erts, ~c"16.0"},
       [{:hal_c2, String.to_charlist(version)}]}
    )

    lib = Path.join([root, "lib", "hal_c2-#{version}"])
    File.mkdir_p!(Path.join(lib, "ebin"))
    erts = Path.join(root, "erts-16.0")
    File.mkdir_p!(Path.join(erts, "bin"))
    cache = Source.cache_dir(version)
    File.mkdir_p!(cache)
    File.write!(Path.join(cache, "bundle.tar.gz"), "")

    for path <- [rel, lib, erts, cache],
        do: File.touch!(path, System.os_time(:second) - 7200)
  end

  test "a bundle arrives in pieces, is checked, and is offered to peers once", %{tmp_dir: dir} do
    # A checkout-built version: a published one without a release signature
    # is kept local-only and not offered (the signature tests cover that).
    version = "2.0.0-local.test"
    archive = Path.join(dir, "b.tar.gz")
    File.write!(archive, :crypto.strong_rand_bytes(600_000))
    sum = :crypto.hash(:sha256, File.read!(archive)) |> Base.encode16(case: :lower)

    :ok = Source.receive_part(version, "darwin-arm64", :begin)

    archive
    |> File.stream!(256 * 1024)
    |> Enum.each(&(:ok = Source.receive_part(version, "darwin-arm64", {:chunk, &1})))

    assert :ok = Source.receive_part(version, "darwin-arm64", {:finish, sum})

    assert %{"sha256" => ^sum, "path" => "/api/upgrade/" <> token} =
             Source.offer(version, "darwin-arm64")

    assert {:ok, path} = Source.take(token)
    assert File.read!(path) == File.read!(archive)
    # A link works once.
    assert Source.take(token) == :error

    :ok = Source.receive_part(version, "darwin-arm64", :begin)
    :ok = Source.receive_part(version, "darwin-arm64", {:chunk, "damaged"})
    assert {:error, _} = Source.receive_part(version, "darwin-arm64", {:finish, sum})
  end

  test "a release with no bundle of its version packs one of its own applications, once",
       %{tmp_dir: dir} do
    root = Path.join(dir, "release")

    staged = %{
      @manifest
      | "version" => "2.1.0",
        "erts" => "17.1",
        "applications" => %{"hal_c2" => "2.1.0"}
    }

    for manifest <- [@manifest, staged] do
      rel = Path.join([root, "releases", manifest["version"]])
      File.mkdir_p!(rel)
      File.write!(Path.join(rel, "upgrade.json"), JSON.encode!(manifest))
    end

    # 2.0.0 runs, and 2.1.0 is staged for the next start.
    File.write!(Path.join([root, "releases", "start_erl.data"]), "17.1 2.1.0\n")

    # 2.0.0 runs exqlite rebuilt at its version, which its release names.
    HalC2.Upgrade.Appup.write_term!(
      Path.join([root, "releases", "2.0.0", "hal_c2.rel"]),
      {:release, {~c"hal_c2", ~c"2.0.0"}, {:erts, ~c"17.0.5"},
       [{:kernel, ~c"11.0.3"}, {:exqlite, ~c"0.41.0+0123456789ab"}, {:hal_c2, ~c"2.0.0"}]}
    )

    # The applications of 2.0.0, ones earlier versions left behind, and 2.1.0's.
    for app <-
          ~w(hal_c2-2.0.0 kernel-11.0.3 exqlite-0.41.0+0123456789ab exqlite-0.41.0 hal_c2-1.9.0 hal_c2-2.1.0),
        do: File.mkdir_p!(Path.join([root, "lib", app, "ebin"]))

    for erts <- ~w(17.0.5 17.1), do: File.mkdir_p!(Path.join([root, "erts-#{erts}", "bin"]))
    System.put_env("RELEASE_ROOT", root)
    :persistent_term.put({Upgrade, :version}, "2.0.0")

    on_exit(fn ->
      System.delete_env("RELEASE_ROOT")
      :persistent_term.erase({Upgrade, :version})
    end)

    # Two `cluster.update`s at once pack it once and agree on it.
    assert [:ok, :ok] =
             1..2
             |> Enum.map(fn _ -> Task.async(fn -> Source.ensure_own("2.0.0") end) end)
             |> Task.await_many()

    archive =
      Path.join([Source.cache_dir("2.0.0"), Source.file_name("2.0.0", Upgrade.platform())])

    sum = :crypto.hash(:sha256, File.read!(archive)) |> Base.encode16(case: :lower)
    assert File.read!(archive <> ".sha256") == sum

    assert File.ls!(Source.cache_dir("2.0.0")) |> Enum.sort() ==
             Enum.sort([
               Path.basename(archive),
               Path.basename(archive) <> ".sha256",
               Path.basename(archive) <> ".local"
             ])

    {:ok, entries} = :erl_tar.table(String.to_charlist(archive), [:compressed])

    dirs =
      entries
      |> Enum.map(&to_string/1)
      |> Enum.map(&(&1 |> Path.split() |> Enum.take(2) |> Path.join()))
      |> Enum.uniq()

    assert "lib/hal_c2-2.0.0" in dirs and "lib/kernel-11.0.3" in dirs and
             "lib/exqlite-0.41.0+0123456789ab" in dirs and "erts-17.0.5/bin" in dirs

    refute "lib/exqlite-0.41.0" in dirs

    assert "releases/2.0.0" in dirs
    refute "lib/hal_c2-1.9.0" in dirs
    refute "lib/hal_c2-2.1.0" in dirs or "releases/2.1.0" in dirs or "erts-17.1/bin" in dirs
  end

  test "putting a bundle again replaces the one unpacked for its version", %{tmp_dir: dir} do
    first = tarball(dir, "first", %{"version" => "2.0.0", "marker" => "first"})
    :ok = Source.put("2.0.0", "darwin-arm64", first)
    assert {:ok, unpacked} = Source.fetch("2.0.0", "darwin-arm64")
    assert Upgrade.manifest(unpacked)["marker"] == "first"

    # The same version built again: its unpacked bundle is stale now.
    second = tarball(dir, "second", %{"version" => "2.0.0", "marker" => "second"})
    :ok = Source.put("2.0.0", "darwin-arm64", second)
    assert {:ok, ^unpacked} = Source.fetch("2.0.0", "darwin-arm64")
    assert Upgrade.manifest(unpacked)["marker"] == "second"
  end

  test "a release reload names the installed MC by --root, else by the checkout's own home" do
    home = &Mix.Tasks.HalC2.Upgrade.installed_home(&1, &2, "/home/u")

    # A checkout's dev profile is not the installed MC's; a HAL_C2_MC_HOME is.
    assert home.(nil, :dev) == {:ok, nil}
    assert home.(nil, {:mc, "/srv/mc"}) == {:ok, {:mc, "/srv/mc"}}
    assert home.("/srv/hal-c2", {:mc, "/srv/mc"}) == {:ok, {:root, "/srv/hal-c2"}}

    # Roots `HalC2.Paths` would quietly trade for the user's profile.
    for root <- ["/home/u/.t3", "/home/u/.hal-c2", "/home/u/.t3/sub", "relative/dir", ""] do
      assert {:error, reason} = home.(root, :dev)
      assert reason =~ inspect(root)
    end
  end

  test "a --root that links into an old home is refused by where it lands", %{tmp_dir: dir} do
    home = &Mix.Tasks.HalC2.Upgrade.installed_home(&1, &2, dir)

    File.mkdir_p!(Path.join(dir, ".t3"))
    into_old = Path.join(dir, "into-old")
    File.ln_s!(Path.join(dir, ".t3"), into_old)
    assert {:error, reason} = home.(into_old, :dev)
    assert reason =~ inspect(into_old)

    File.mkdir_p!(Path.join(dir, "hal-c2"))
    to_valid = Path.join(dir, "to-valid")
    File.ln_s!(Path.join(dir, "hal-c2"), to_valid)
    assert home.(to_valid, :dev) == {:ok, {:root, to_valid}}

    # A root not created yet inside the link is refused by its resolved
    # prefix, not waved through to the no-installed-MC error later.
    assert {:error, _} = home.(Path.join(into_old, "not-created"), :dev)

    # The reverse: a root naming where a linked old home really points.
    other_home = Path.join(dir, "home2")
    real_old = Path.join(dir, "real-old")
    File.mkdir_p!(other_home)
    File.mkdir_p!(real_old)
    File.ln_s!(real_old, Path.join(other_home, ".t3"))

    assert {:error, _} =
             Mix.Tasks.HalC2.Upgrade.installed_home(Path.join(real_old, "sub"), :dev, other_home)
  end

  test "the built version is read from the app's build, or nil without one", %{tmp_dir: dir} do
    lib = Path.join(dir, "hal_c2")
    File.mkdir_p!(Path.join(lib, "ebin"))

    File.write!(
      Path.join([lib, "ebin", "hal_c2.app"]),
      ~s({application, hal_c2, [{vsn, "1.2.3"}]}.\n)
    )

    assert Mix.Tasks.HalC2.Upgrade.built_version(lib) == "1.2.3"
    assert Mix.Tasks.HalC2.Upgrade.built_version(Path.join(dir, "missing")) == nil

    File.write!(Path.join([lib, "ebin", "hal_c2.app"]), ~s({application, hal_c2, []}.\n))
    assert Mix.Tasks.HalC2.Upgrade.built_version(lib) == nil
  end

  test "--release with named MCs is refused, as the mise wrapper refuses it" do
    assert_raise Mix.Error, ~r/name no MCs/, fn ->
      Mix.Tasks.HalC2.Upgrade.run(["--release", "hal_c2@host"])
    end
  end

  test "a leftover temp beside the archive does not affect fetch", %{tmp_dir: dir} do
    first = tarball(dir, "first", %{"version" => "2.0.0", "marker" => "first"})
    :ok = Source.put("2.0.0", "darwin-arm64", first)
    assert {:ok, unpacked} = Source.fetch("2.0.0", "darwin-arm64")
    assert Upgrade.manifest(unpacked)["marker"] == "first"

    # A stopped put's torn copy sits beside the archive under its temp name,
    # never on it: the previous bundle is still the one fetched.
    target =
      Path.join(Source.cache_dir("2.0.0"), Source.file_name("2.0.0", "darwin-arm64"))

    File.write!(target <> ".put-stopped", "torn")
    assert {:ok, ^unpacked} = Source.fetch("2.0.0", "darwin-arm64")
    assert Upgrade.manifest(unpacked)["marker"] == "first"
  end

  test "a put that fails raises, keeps the previous bundle and leaves no temp", %{tmp_dir: dir} do
    first = tarball(dir, "first", %{"version" => "2.0.0", "marker" => "first"})
    :ok = Source.put("2.0.0", "darwin-arm64", first)
    assert {:ok, unpacked} = Source.fetch("2.0.0", "darwin-arm64")

    assert_raise File.CopyError, fn ->
      Source.put("2.0.0", "darwin-arm64", Path.join(dir, "missing.tar.gz"))
    end

    temps = fn version ->
      version |> Source.cache_dir() |> File.ls!() |> Enum.filter(&(&1 =~ ".put-"))
    end

    assert temps.("2.0.0") == []
    assert {:ok, ^unpacked} = Source.fetch("2.0.0", "darwin-arm64")
    assert Upgrade.manifest(unpacked)["marker"] == "first"

    # A failure after the copy reached its temp (here the rename, onto a
    # directory standing where the archive goes) removes the temp too.
    File.mkdir_p!(Path.join(Source.cache_dir("3.0.0"), Source.file_name("3.0.0", "darwin-arm64")))

    assert_raise File.RenameError, fn -> Source.put("3.0.0", "darwin-arm64", first) end
    assert temps.("3.0.0") == []
  end

  test "--root is refused, before any build, unless it comes with --release alone" do
    for args <- [
          ["--root", "/srv/hal-c2"],
          ["--root", "/srv/hal-c2", "--dev"],
          ["--root", "/srv/hal-c2", "hal_c2@host"],
          ["--root", "/srv/hal-c2", "--release", "hal_c2@host"]
        ] do
      assert_raise Mix.Error, ~r/use it with --release alone/, fn ->
        Mix.Tasks.HalC2.Upgrade.run(args)
      end
    end
  end

  test "a bundle replaced in the cache by any writer is unpacked again", %{tmp_dir: dir} do
    # A checkout-built version, so replacing the archive and its checksum is
    # the whole story; a published bundle replaced without its signature is
    # refused instead (the signature tests cover that).
    version = "2.0.0-local.test"

    :ok =
      Source.put(
        version,
        "darwin-arm64",
        tarball(dir, "first", %{"version" => version, "marker" => "first"})
      )

    assert {:ok, unpacked} = Source.fetch(version, "darwin-arm64")

    # As a download from a peer or the release URL leaves it, or a put that stopped
    # after writing: the new archive and its checksum, the old unpack still beside them.
    second = tarball(dir, "second", %{"version" => version, "marker" => "second"})
    archive = Path.join(Source.cache_dir(version), Source.file_name(version, "darwin-arm64"))
    File.cp!(second, archive)
    sum = Base.encode16(:crypto.hash(:sha256, File.read!(second)), case: :lower)
    File.write!(archive <> ".sha256", sum)

    assert {:ok, ^unpacked} = Source.fetch(version, "darwin-arm64")
    assert Upgrade.manifest(unpacked)["marker"] == "second"
  end

  # A bundle archive whose manifest is `manifest`, packed as `mix hal_c2.bundle` does.
  defp tarball(dir, name, manifest) do
    archive = Path.join(dir, name <> ".tar.gz")
    entry = {~c"releases/#{manifest["version"]}/upgrade.json", JSON.encode!(manifest)}
    :ok = :erl_tar.create(String.to_charlist(archive), [entry], [:compressed])
    archive
  end

  test "a code-only version's release is the running one with the bundle's own code", %{
    tmp_dir: dir
  } do
    root = Path.join(dir, "release")
    bundle = Path.join(dir, "bundle")

    running =
      Map.merge(@manifest, %{"version" => "1.0.0", "storeSchema" => 2})
      |> put_in(["applications", "hal_c2"], "1.0.0")

    # Built elsewhere: none of its runtime, platform or dependencies is taken.
    target =
      Map.merge(@manifest, %{
        "erts" => "17.0.6",
        "platform" => "linux-x64",
        "applications" => %{"hal_c2" => "2.0.0", "kernel" => "11.0.4"}
      })

    app = fn vsn, modules ->
      {:application, :hal_c2, [vsn: String.to_charlist(vsn), modules: modules]}
    end

    script =
      {:script, {~c"hal_c2", ~c"1.0.0"},
       [
         {:path, [~c"$ROOT/lib/kernel-11.0.3/ebin"]},
         {:primLoad, [:kernel]},
         {:path,
          [~c"$RELEASE_LIB/../releases/1.0.0/consolidated", ~c"$RELEASE_LIB/hal_c2-1.0.0/ebin"]},
         {:primLoad, [:"Elixir.HalC2.Old"]},
         {:apply, {:application, :load, [{:application, :kernel, [vsn: ~c"11.0.3"]}]}},
         {:apply, {:application, :load, [app.("1.0.0", [:"Elixir.HalC2.Old"])]}}
       ]}

    old_lib = Path.join([root, "lib", "hal_c2-1.0.0"])
    File.mkdir_p!(Path.join(old_lib, "priv/cursor-acp/node_modules"))
    File.write!(Path.join(old_lib, "priv/cursor-acp/node_modules/native"), "this platform's")
    File.mkdir_p!(Path.join(old_lib, "priv/bin"))
    File.write!(Path.join(old_lib, "priv/bin/hal-c2-machine-files"), "this platform's helper")
    old_rel = Path.join([root, "releases", "1.0.0"])
    File.mkdir_p!(Path.join(old_rel, "consolidated"))
    File.write!(Path.join(old_rel, "start.boot"), :erlang.term_to_binary(script))
    File.write!(Path.join(old_rel, "sys.config"), ~s([{a, "/releases/1.0.0/runtime.exs"}].\n))

    File.write!(
      Path.join(old_rel, "hal_c2.rel"),
      :io_lib.format("~p.~n", [
        {:release, {~c"hal_c2", ~c"1.0.0"}, {:erts, ~c"17.0.5"},
         [{:kernel, ~c"11.0.3"}, {:hal_c2, ~c"1.0.0", :permanent}]}
      ])
    )

    new_lib = Path.join([bundle, "lib", "hal_c2-2.0.0"])
    File.mkdir_p!(Path.join(new_lib, "ebin"))
    File.mkdir_p!(Path.join(new_lib, "priv/cursor-acp/node_modules"))
    File.write!(Path.join(new_lib, "priv/cursor-acp/node_modules/native"), "another platform's")
    # Built on macOS, the bundle has no machine-files helper and no `priv/bin` for it.
    modules = [:"Elixir.HalC2.Old", :"Elixir.HalC2.New"]

    File.write!(
      Path.join(new_lib, "ebin/hal_c2.app"),
      :io_lib.format("~p.~n", [app.("2.0.0", modules)])
    )

    File.mkdir_p!(Path.join([bundle, "releases", "2.0.0", "consolidated"]))
    File.write!(Path.join([bundle, "releases", "2.0.0", "consolidated", "P.beam"]), "new")

    assert :ok = Upgrade.Code.install(bundle, root, running, target)

    new_rel = Path.join([root, "releases", "2.0.0"])

    assert {:script, {~c"hal_c2", ~c"2.0.0"},
            [
              {:path, [~c"$ROOT/lib/kernel-11.0.3/ebin"]},
              {:primLoad, [:kernel]},
              {:path,
               [
                 ~c"$RELEASE_LIB/../releases/2.0.0/consolidated",
                 ~c"$RELEASE_LIB/hal_c2-2.0.0/ebin"
               ]},
              {:primLoad, ^modules},
              {:apply, {:application, :load, [{:application, :kernel, [vsn: ~c"11.0.3"]}]}},
              {:apply, {:application, :load, [loaded]}}
            ]} = Path.join(new_rel, "start.boot") |> File.read!() |> :erlang.binary_to_term()

    assert loaded == app.("2.0.0", modules)

    assert {:ok, [{:script, {_, ~c"2.0.0"}, _}]} =
             :file.consult(Path.join(new_rel, "start.script"))

    assert {:ok,
            [
              {:release, {~c"hal_c2", ~c"2.0.0"}, {:erts, ~c"17.0.5"},
               [{:kernel, ~c"11.0.3"}, {:hal_c2, ~c"2.0.0", :permanent}]}
            ]} = :file.consult(Path.join(new_rel, "hal_c2.rel"))

    assert File.read!(Path.join(new_rel, "sys.config")) =~ "/releases/2.0.0/runtime.exs"
    assert File.read!(Path.join(new_rel, "consolidated/P.beam")) == "new"

    assert File.read!(
             Path.join([root, "lib", "hal_c2-2.0.0", "priv/cursor-acp/node_modules/native"])
           ) ==
             "this platform's"

    assert File.read!(Path.join([root, "lib", "hal_c2-2.0.0", "priv/bin/hal-c2-machine-files"])) ==
             "this platform's helper"

    assert %{
             "version" => "2.0.0",
             "erts" => "17.0.5",
             "platform" => "darwin-arm64",
             "applications" => %{"hal_c2" => "2.0.0", "kernel" => "11.0.3", "exqlite" => "0.41.0"}
           } = manifest = JSON.decode!(File.read!(Path.join(new_rel, "upgrade.json")))

    # The bundle names no store schema, so the running code's says nothing about it.
    refute Map.has_key?(manifest, "storeSchema")
  end

  test "the installed MC's record is found under a named root, and named when absent",
       %{tmp_dir: dir} do
    home = {:root, dir}

    assert {:error, reason} =
             Mix.Tasks.HalC2.Upgrade.installed_record(home, %{}, dir)

    assert reason =~ "No installed MC has run here"
    assert reason =~ Path.join(HalC2.Paths.mc_dirs(home, %{}, dir).state, "server-runtime.json")
    assert reason =~ "--root"

    dirs = HalC2.Paths.mc_dirs(home, %{}, dir)
    File.mkdir_p!(dirs.state)
    File.mkdir_p!(dirs.data)
    File.write!(Path.join(dirs.state, "server-runtime.json"), ~s({"origin":"http://127.0.0.1:9"}))
    File.write!(Path.join(dirs.data, "access-token"), "tok\n")

    assert {:ok, "http://127.0.0.1:9", "tok"} =
             Mix.Tasks.HalC2.Upgrade.installed_record(home, %{}, dir)
  end

  test "a broken installed MC record is named, not read as no MC here", %{tmp_dir: dir} do
    home = {:root, dir}
    dirs = HalC2.Paths.mc_dirs(home, %{}, dir)
    record = Path.join(dirs.state, "server-runtime.json")
    token = Path.join(dirs.data, "access-token")
    File.mkdir_p!(dirs.state)
    File.mkdir_p!(dirs.data)

    File.write!(record, "not json")
    File.write!(token, "tok\n")

    assert {:error, reason} = Mix.Tasks.HalC2.Upgrade.installed_record(home, %{}, dir)
    assert reason =~ "Could not decode"
    assert reason =~ "server-runtime.json"
    refute reason =~ "No installed MC has run"

    File.write!(record, ~s({}))
    assert {:error, reason} = Mix.Tasks.HalC2.Upgrade.installed_record(home, %{}, dir)
    assert reason =~ "no \"origin\""

    File.write!(record, ~s({"origin":"http://127.0.0.1:9"}))
    File.rm!(token)
    File.mkdir_p!(token)
    assert {:error, reason} = Mix.Tasks.HalC2.Upgrade.installed_record(home, %{}, dir)
    assert reason =~ "Could not read"
    assert reason =~ "access-token"
  end

  # An MC from before the local proof answers it 404, as any unknown path: it is
  # pointed at the build just made, in the home it runs from, not told no MC runs.
  test "an installed MC from before the local proof is told to install this build" do
    bundle = "/build/hal-c2-mc-2.0.0-linux-x64.tar.gz"

    for {home, command} <- [
          {{:root, "/srv/hal-c2"},
           "`HAL_C2_HOME='/srv/hal-c2' '/build/hal-c2-mc-2.0.0-linux-x64' install`"},
          {{:mc, "/srv/my MC's"},
           ~S(`HAL_C2_MC_HOME='/srv/my MC'\''s' '/build/hal-c2-mc-2.0.0-linux-x64' install`)},
          {nil, "`'/build/hal-c2-mc-2.0.0-linux-x64' install`"}
        ] do
      base = "http://127.0.0.1:#{answering_404()}"

      assert {:error, message} = Mix.Tasks.HalC2.Upgrade.proved(base, "token", bundle, home)
      assert message =~ "predates the proof"
      assert String.ends_with?(message, command), message
    end
  end

  # A listener answering one request 404, as an MC without the route does.
  defp answering_404 do
    {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(listen)

    spawn_link(fn ->
      {:ok, socket} = :gen_tcp.accept(listen)
      {:ok, _request} = :gen_tcp.recv(socket, 0, 5_000)
      :gen_tcp.send(socket, "HTTP/1.1 404 Not Found\r\ncontent-length: 0\r\n\r\n")
      :gen_tcp.close(socket)
    end)

    port
  end

  test "a socket opened before an upgrade keeps its subscriptions" do
    # Its state as the previous version kept it: one id per watched config, one
    # per followed stream, and one id per followed terminal.
    old = %{
      session: nil,
      subs: %{
        1 => {:config, node()},
        2 => {:stream, node(), "th-old"},
        3 => {:terminal, node(), {"th-old", "term-1"}}
      },
      by_stream: %{"th-old" => 2},
      by_terminal: %{{:settings, node()} => 1, {"th-old", "term-1"} => 3},
      buffers: %{},
      item_types: %{},
      flush_scheduled: false
    }

    assert {:push, [{:text, frame}], state} =
             HalC2.Web.Socket.handle_info({:hal_c2_keybindings, node(), []}, old)

    assert %{"t" => "config.keybindings", "id" => 1} = JSON.decode!(IO.iodata_to_binary(frame))
    assert state.v == 15
    assert state.scopes == :all
    refute Map.has_key?(state, :item_types)
    assert state.by_terminal[{:settings, node()}] == %{1 => nil}
    # A terminal followed before has no snapshot sequence recorded, so it is
    # held per subscription with a nil floor and is told everything, as it was.
    assert state.by_terminal[{"th-old", "term-1"}] == %{3 => nil}
    assert state.subs[3] == {:terminal, node(), {"th-old", "term-1"}}
    assert state.monitors == %{}
    assert state.shell == %{}
    assert state.terminals == %{}
    assert state.lost == %{}
    assert state.terminal_windows == %{}
    assert state.unreached == %{}
    # A stream followed before sends no tag, and is keyed by the MC `subs` names.
    assert state.by_stream == %{{node(), "th-old"} => {2, nil}}

    # The migrated terminal subscription still receives its terminal's events
    # under its own id.
    assert {:push, [{:text, frame}], _state} =
             HalC2.Web.Socket.handle_info(
               {:hal_c2_terminal, {"th-old", "term-1"},
                %{"type" => "output", "data" => "hi", "sequence" => 1}},
               state
             )

    assert %{"t" => "terminal", "id" => 3} = JSON.decode!(IO.iodata_to_binary(frame))
  end

  # A socket opened before sessions were rechecked on a timer starts the timer as it
  # migrates, so one that only listens to its subscriptions still loses a revoked session.
  test "a v11 socket with a session starts its session recheck" do
    Application.put_env(:hal_c2, :session_recheck_ms, 0)
    on_exit(fn -> Application.delete_env(:hal_c2, :session_recheck_ms) end)

    state = %{
      v: 11,
      session: "sess-old",
      scopes: :all,
      subs: %{1 => {:config, node()}},
      by_stream: %{},
      by_terminal: %{{:settings, node()} => %{1 => nil}},
      buffers: %{},
      flush_scheduled: false
    }

    assert {:push, _, migrated} =
             HalC2.Web.Socket.handle_info({:hal_c2_keybindings, node(), []}, state)

    assert migrated.v == 15
    assert_receive :recheck_session, 1_000

    refute_received :recheck_session

    assert {:push, _, %{v: 15}} =
             HalC2.Web.Socket.handle_info(
               {:hal_c2_keybindings, node(), []},
               %{state | session: nil}
             )

    refute_receive :recheck_session, 200
  end

  # A one-shot migration (new code installed, or the socket closing) gives the whole
  # current state, not one a later frame must finish.
  test "a v12 socket migrated once has every key of the current version" do
    state = %{
      v: 12,
      session: nil,
      scopes: :all,
      subs: %{},
      by_stream: %{},
      by_terminal: %{},
      buffers: %{},
      flush_scheduled: false
    }

    assert {:ok, migrated} = HalC2.Web.Socket.handle_info(:hal_c2_code_installed, state)
    assert %{v: 15, unreached: %{}, services: %{}, watching: %{}} = migrated
  end

  test "a v6 socket's terminal subscription migrates to per-subscription state" do
    # The exact v6 shape: a terminal is held as a single subscription id, while
    # a watched config is already a list of ids. This socket followed the
    # terminal twice (2, then 3 recorded last in v6's single slot as 2 went
    # in — the overwrite v7 fixes), and rebuilding from `subs` revives both.
    state = %{
      v: 6,
      session: nil,
      scopes: :all,
      subs: %{
        1 => {:config, node()},
        2 => {:terminal, node(), {"th-6", "term-1"}},
        3 => {:terminal, node(), {"th-6", "term-1"}}
      },
      by_stream: %{},
      by_terminal: %{{"th-6", "term-1"} => 2, {:settings, node()} => [1]},
      monitors: %{},
      shell: %{},
      buffers: %{},
      flush_scheduled: false
    }

    assert {:push, [{:text, frame}], migrated} =
             HalC2.Web.Socket.handle_info({:hal_c2_keybindings, node(), []}, state)

    assert %{"t" => "config.keybindings", "id" => 1} = JSON.decode!(IO.iodata_to_binary(frame))
    assert migrated.v == 15
    assert migrated.subs == state.subs
    # The terminal entry holds both subscriptions `subs` held; the config entry
    # holds its one by id too, with no watch ref of its own (v8).
    assert migrated.by_terminal == %{
             {"th-6", "term-1"} => %{2 => nil, 3 => nil},
             {:settings, node()} => %{1 => nil}
           }

    # With a nil floor each migrated subscription is told everything that
    # follows, under its own id.
    assert {:push, frames, _} =
             HalC2.Web.Socket.handle_info(
               {:hal_c2_terminal, {"th-6", "term-1"},
                %{"type" => "output", "data" => "hi", "sequence" => 9}},
               migrated
             )

    ids =
      for {:text, frame} <- frames,
          do: frame |> IO.iodata_to_binary() |> JSON.decode!() |> Map.fetch!("id")

    assert Enum.sort(ids) == [2, 3]
  end

  test "config subscriptions an upgrade carried over keep their one watch until the last goes" do
    # Stands in for HalC2.Settings: says which unwatches reach it.
    test = self()

    settings =
      spawn_link(fn ->
        Process.register(self(), HalC2.Settings)
        send(test, :registered)

        Stream.repeatedly(fn ->
          receive do: ({:"$gen_cast", {:unwatch, _pid, ref}} -> send(test, {:unwatched, ref}))
        end)
        |> Stream.run()
      end)

    assert_receive :registered
    on_exit(fn -> Process.exit(settings, :kill) end)

    # Two pages showing settings on a socket from before refs, which shared one watch.
    old = %{
      v: 6,
      session: nil,
      scopes: :all,
      subs: %{1 => {:config, node()}, 2 => {:config, node()}},
      by_stream: %{},
      by_terminal: %{{:settings, node()} => [1, 2]},
      monitors: %{},
      shell: %{},
      buffers: %{},
      flush_scheduled: false
    }

    unsub = fn id, state ->
      {:ok, state} =
        HalC2.Web.Socket.handle_in({~s({"t":"unsub","id":#{id}}), [opcode: :text]}, state)

      state
    end

    state = unsub.(1, old)
    assert state.by_terminal[{:settings, node()}] == %{2 => nil}
    # Only how long the unwatch a bug would send is looked for.
    refute_receive {:unwatched, _}, 200

    state = unsub.(2, state)
    refute Map.has_key?(state.by_terminal, {:settings, node()})
    assert_receive {:unwatched, nil}
  end

  # Going back in place closes a socket from a newer version (v13's streams are keyed by
  # MC, which v12 cannot read), and its client reconnects: no version can read a state
  # from after it, whose callbacks would call themselves for good.
  test "a socket from a newer version is closed" do
    assert {:push, _hello, state} = HalC2.Web.Socket.init([])
    # 15, not readable by 14, which cannot let go of a browser held by watch ref.
    assert state.v == 15

    newer = %{state | v: state.v + 1}
    ping = {~s({"t":"ping"}), [opcode: :text]}

    for handle <- [
          fn -> HalC2.Web.Socket.handle_in(ping, newer) end,
          fn -> HalC2.Web.Socket.handle_info(:flush, newer) end
        ] do
      # Not answering is how it fails, so it is asked from a process of its own.
      {pid, ref} = spawn_monitor(fn -> exit({:answered, handle.()}) end)
      assert_receive {:DOWN, ^ref, :process, ^pid, answer}, 5_000, "the socket never answered"
      assert {:answered, {:stop, :normal, {1012, _reason}, ^newer}} = answer
    end
  end

  test "a message without a tag is only for a stream followed before an upgrade" do
    tag = {node(), make_ref()}

    state = %{
      v: 7,
      session: nil,
      scopes: :all,
      subs: %{2 => {:stream, node(), "th"}},
      by_stream: %{"th" => {2, tag}},
      by_terminal: %{},
      monitors: %{},
      shell: %{},
      buffers: %{2 => %{events: [], bytes: 0, replay: false}},
      flush_scheduled: false
    }

    # One still on its way from the subscription the upgrade carried over. The
    # v7 state is first migrated to v15, so the returned state is that migration
    # (less `opened_at`, the clock at migration).
    migrated =
      Map.merge(state, %{
        v: 15,
        by_stream: %{{node(), "th"} => {2, tag}},
        terminals: %{},
        lost: %{},
        unreached: %{},
        services: %{},
        terminal_windows: %{},
        following: %{},
        trace: nil,
        watching: %{}
      })

    assert {:ok, got} = HalC2.Web.Socket.handle_info({:hal_c2_stream, "th", :resync}, state)
    assert is_integer(got.opened_at)
    assert Map.delete(got, :opened_at) == migrated

    assert {:push, [{:text, frame}], _} =
             HalC2.Web.Socket.handle_info({:hal_c2_stream, {"th", tag}, :resync}, state)

    assert %{"t" => "resync", "id" => 2} = JSON.decode!(IO.iodata_to_binary(frame))

    # The subscription the upgrade carried over still hears it.
    old = %{state | by_stream: %{"th" => {2, nil}}}
    assert {:push, [_], _} = HalC2.Web.Socket.handle_info({:hal_c2_stream, "th", :resync}, old)
  end
end

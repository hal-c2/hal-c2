defmodule HalC2.Vcs.SubmodulesTest do
  use ExUnit.Case, async: false

  import HalC2.Test.Env

  alias HalC2.Test.CloneGate
  alias HalC2.Vcs

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    # Not the git settings of the machine this runs on.
    put_system("GIT_CONFIG_GLOBAL", "/dev/null")
    put_system("GIT_CONFIG_NOSYSTEM", "1")
    put_app(:home, Path.join(dir, "home"))

    on_exit(
      CloneGate.git_config(%{"protocol.file.allow" => "always", "protocol.ext.allow" => "always"})
    )

    start_supervised!(HalC2.Settings)
    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(HalC2.Streams)
    start_supervised!(HalC2.Shell)

    # "lost" comes before "ui" in what git clones and checks out, "zeta" after it.
    for name <- ~w(icons lost ui zeta shop), do: repo(dir, name)
    add(dir, "ui", ~w(icons lost))
    %{shop: Path.join(dir, "shop"), dir: dir}
  end

  test "submodules that were cloned are filled when another cannot be", %{shop: shop, dir: dir} do
    add(dir, "shop", ~w(lost ui zeta))
    pinned = git!(shop, ~w(rev-parse HEAD:ui))
    git!(Path.join(dir, "ui"), ~w(commit -q --allow-empty -m newer))
    File.rename!(Path.join(dir, "lost"), Path.join(dir, "gone"))
    worktree = worktree(shop)

    assert {:error, detail} = Vcs.init_submodules(shop, worktree)
    assert detail =~ "lost"

    assert git!(Path.join(worktree, "ui"), ~w(rev-parse HEAD)) == pinned
    assert git!(Path.join(worktree, "ui"), ~w(status --porcelain)) == ""
    assert git!(worktree, ~w(status --porcelain)) == ""
    # The one that fails inside "ui" takes neither its sibling there nor "zeta" with it.
    for name <- ~w(ui ui/icons zeta), do: assert(filled?(worktree, name), name)
    for name <- ~w(lost ui/lost), do: assert(File.ls!(Path.join(worktree, name)) == [], name)
  end

  test "a failure inside a submodule leaves the rest filled", %{shop: shop, dir: dir} do
    add(dir, "shop", ~w(ui zeta))
    File.rename!(Path.join(dir, "lost"), Path.join(dir, "gone"))
    worktree = worktree(shop)

    assert {:error, _} = Vcs.init_submodules(shop, worktree)
    for name <- ~w(ui ui/icons zeta), do: assert(filled?(worktree, name), name)
  end

  # Put there from a thread's checkpoint: git would stop at it, and must not write over it.
  test "files in a submodule's place are kept, and the others filled, when one cannot be cloned",
       %{shop: shop, dir: dir} do
    add(dir, "shop", ~w(icons lost ui zeta))
    File.rename!(Path.join(dir, "lost"), Path.join(dir, "gone"))
    worktree = worktree(shop)
    File.write!(Path.join(worktree, "icons/README.md"), "mine\n")

    assert {:error, detail} = Vcs.init_submodules(shop, worktree)
    assert detail =~ "lost"
    refute detail =~ "icons"
    assert File.ls!(Path.join(worktree, "icons")) == ["README.md"]
    assert File.read!(Path.join(worktree, "icons/README.md")) == "mine\n"
    for name <- ~w(ui ui/icons zeta), do: assert(filled?(worktree, name), name)
  end

  test "submodules one level deep stay so when one fails", %{shop: shop, dir: dir} do
    add(dir, "shop", ~w(lost ui))
    File.rename!(Path.join(dir, "lost"), Path.join(dir, "gone"))
    worktree = worktree(shop)
    File.write!(Path.join(worktree, "hal-c2.json"), ~s({"worktreeSubmodules": "top-level"}))

    assert {:error, _} = Vcs.init_submodules(shop, worktree)
    assert filled?(worktree, "ui")
    refute filled?(worktree, "ui/icons")
  end

  test "work in a submodule that was filled before is kept", %{shop: shop, dir: dir} do
    add(dir, "shop", ~w(icons lost))
    worktree = worktree(shop)
    assert :ok = Vcs.init_submodules(shop, worktree)

    File.write!(Path.join(worktree, "icons/README.md"), "mine\n")
    git!(worktree, ~w(submodule deinit -q -f lost))
    File.rm_rf!(Path.join(git!(worktree, ~w(rev-parse --absolute-git-dir)), "modules/lost"))
    File.rename!(Path.join(dir, "lost"), Path.join(dir, "gone"))

    assert {:error, _} = Vcs.init_submodules(shop, worktree)
    assert File.read!(Path.join(worktree, "icons/README.md")) == "mine\n"
  end

  test "the time limit of a checkout does not cut off the clone of a submodule", %{
    shop: shop,
    dir: dir
  } do
    add(dir, "shop", ~w(zeta))
    port = CloneGate.listen()
    held = CloneGate.transport_url(port, "zeta", Path.join(dir, "zeta"))
    git!(shop, ["config", "submodule.zeta.url", held])
    worktree = worktree(shop)
    put_app(:worktree_timeout, 1)

    filling = Task.async(fn -> Vcs.init_submodules(shop, worktree) end)
    CloneGate.release(CloneGate.await("zeta"), "ok")
    assert Task.await(filling, HalC2.Test.Wait.ms()) == :ok
    assert filled?(worktree, "zeta")
  end

  defp worktree(shop) do
    path = Path.join(Path.dirname(shop), "worktree")
    git!(shop, ["worktree", "add", "-q", "--detach", path])
    path
  end

  defp filled?(worktree, name), do: File.exists?(Path.join([worktree, name, "README.md"]))

  defp repo(dir, name) do
    root = Path.join(dir, name)
    git!(dir, ["init", "-q", "-b", "main", root])

    for {key, value} <- [name: "Test", email: "test@example.com"],
        do: git!(root, ["config", "user.#{key}", value])

    File.write!(Path.join(root, "README.md"), "# #{name}\n")
    git!(root, ~w(add README.md))
    git!(root, ~w(commit -q -m init))
  end

  defp add(dir, name, submodules) do
    root = Path.join(dir, name)

    for submodule <- submodules,
        do: git!(root, ["submodule", "add", "-q", Path.join(dir, submodule), submodule])

    git!(root, ~w(commit -q -m submodules))
  end

  defp git!(root, args) do
    {out, status} = System.cmd("git", args, cd: root, stderr_to_stdout: true)
    assert status == 0, "git #{Enum.join(args, " ")}: #{out}"
    String.trim(out)
  end
end

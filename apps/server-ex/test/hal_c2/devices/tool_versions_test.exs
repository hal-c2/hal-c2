defmodule HalC2.Devices.ToolVersionsTest do
  use ExUnit.Case, async: false

  alias HalC2.Devices.ToolVersions

  @moduletag :tmp_dir
  @entry "node_modules/tool/cli.mjs"
  @init "1 0 Ss /sbin/init"

  setup %{tmp_dir: dir} do
    bin = Path.join(dir, "bin")
    path = System.get_env("PATH", "")
    File.mkdir_p!(bin)
    System.put_env("PATH", bin <> ":" <> path)
    Application.put_env(:hal_c2, :os_type, {:unix, :linux})

    on_exit(fn ->
      System.put_env("PATH", path)
      Application.delete_env(:hal_c2, :os_type)
    end)

    root = Path.join(dir, "tools/tool")

    for {version, day} <- Enum.with_index(~w(1.0.0 1.1.0 1.3.0 1.2.0 2.0.0), 1),
        do: plant(root, version, day)

    ps(dir, [@init])
    %{root: root}
  end

  test "keeps the required version, the last installed before it, and any that runs", %{
    root: root,
    tmp_dir: dir
  } do
    ps(dir, [@init, "7 1 Sl node /elsewhere/tool/1.0.0/#{@entry} --port 1"])
    assert {:ok, removed} = ToolVersions.prune(root, @entry, "2.0.0")
    assert Enum.sort(removed) == ~w(1.1.0 1.3.0)
    assert ToolVersions.list(root, @entry) == {:ok, ~w(1.0.0 1.2.0 2.0.0)}
  end

  test "a version whose number another one's starts with is not taken for running", %{
    root: root,
    tmp_dir: dir
  } do
    plant(root, "1.1.0-rc.1", 1)
    ps(dir, [@init, "7 1 S node /x/tool/1.1.0-rc.1/#{@entry}"])
    assert {:ok, removed} = ToolVersions.prune(root, @entry, "2.0.0")
    assert "1.1.0" in removed
    refute "1.1.0-rc.1" in removed
  end

  test "removes nothing until the required version is complete", %{root: root} do
    File.rm!(Path.join(root, "2.0.0/.install-complete"))
    before = File.ls!(root)
    assert ToolVersions.prune(root, @entry, "2.0.0") == {:ok, []}
    assert File.ls!(root) -- [".prune.lock"] == before
  end

  test "leaves what it does not recognise, and never follows a link", %{root: root, tmp_dir: dir} do
    outside = Path.join(dir, "outside")
    plant(outside, "1.1.1", 1)
    File.ln_s!(Path.join(outside, "1.1.1"), Path.join(root, "1.1.1"))
    File.ln_s!(outside, Path.join(root, ".removing-1.1.2"))
    plant(root, "latest", 1)
    plant(root, ".staging-abc", 1)
    plant(Path.join(dir, "tools/other"), "1.0.0", 1)
    File.mkdir_p!(Path.join(root, ".removing-notes"))
    File.write!(Path.join(root, "1.0.9"), "a file")
    # Marked complete, but as another version, or without the tool in it.
    for version <- ~w(1.0.7 1.0.8), do: plant(root, version, 1)
    :ok = ToolVersions.mark_complete(Path.join(root, "1.0.7"), "1.0.6")
    File.rm!(Path.join([root, "1.0.8", @entry]))

    assert {:ok, [_ | _]} = ToolVersions.prune(root, @entry, "2.0.0")

    kept =
      ~w(.prune.lock .removing-1.1.2 .removing-notes .staging-abc 1.0.7 1.0.8 1.0.9 1.1.1
         1.2.0 2.0.0 latest)

    assert Enum.sort(File.ls!(root)) == kept
    assert ToolVersions.complete?(outside, @entry, "1.1.1")
    assert ToolVersions.complete?(Path.join(dir, "tools/other"), @entry, "1.0.0")
  end

  test "a tool folder that is itself a link is left alone", %{root: root, tmp_dir: dir} do
    link = Path.join(dir, "linked")
    File.ln_s!(root, link)
    assert ToolVersions.prune(link, @entry, "2.0.0") == {:ok, []}
    assert {:ok, [_, _, _, _, _]} = ToolVersions.list(root, @entry)
  end

  for {what, os, lines} <- [
        {"a process whose command line is hidden", :linux, [@init, "9 1 S [node]"]},
        {"one a Mac hides", :darwin, [@init, "9 1 S (node)"]},
        {"a line that does not parse", :linux, [@init, "nonsense"]},
        {"a list without process 1", :linux, ["9 8 S node server.mjs"]},
        {"an empty list", :linux, []},
        {"a system whose processes it cannot list", :freebsd, [@init]}
      ] do
    test "removes nothing for #{what}", %{root: root, tmp_dir: dir} do
      Application.put_env(:hal_c2, :os_type, {:unix, unquote(os)})
      ps(dir, unquote(lines))
      assert {:error, reason} = ToolVersions.prune(root, @entry, "2.0.0")
      assert reason =~ "cannot be"
      assert {:ok, [_, _, _, _, _]} = ToolVersions.list(root, @entry)
    end
  end

  test "removes nothing when the process list fails", %{root: root, tmp_dir: dir} do
    script(dir, "echo '#{@init}'; exit 1")
    assert {:error, reason} = ToolVersions.prune(root, @entry, "2.0.0")
    assert reason =~ "exit code 1"
    assert {:ok, [_, _, _, _, _]} = ToolVersions.list(root, @entry)
  end

  test "processes with no command line to read are not unknown", %{root: root, tmp_dir: dir} do
    ps(dir, [
      @init,
      "2 0 S [kthreadd]",
      "3 2 I< [kworker/0:0]",
      "8 1 Z [sh] <defunct>",
      "9 1 S (sd-pam)"
    ])

    assert {:ok, [_ | _]} = ToolVersions.prune(root, @entry, "2.0.0")
  end

  test "a process caught as it starts is looked at again", %{root: root, tmp_dir: dir} do
    script(dir, """
    echo '#{@init}'
    [ -e "#{dir}/again" ] && exec echo "9 1 S node /x/tool/1.0.0/#{@entry}"
    touch "#{dir}/again"; echo '9 1 R [sleep]'
    """)

    assert {:ok, removed} = ToolVersions.prune(root, @entry, "2.0.0")
    refute "1.0.0" in removed
  end

  test "a removal that was cut off is not listed, and the next one finishes it", %{root: root} do
    plant(root, ".removing-0.9.0", 1)
    refute "0.9.0" in elem(ToolVersions.list(root, @entry), 1)
    assert {:ok, _} = ToolVersions.prune(root, @entry, "2.0.0")
    refute File.exists?(Path.join(root, ".removing-0.9.0"))
  end

  test "versions that cannot be read are an error, not none", %{root: root} do
    hidden = Path.join(root, "1.1.0")
    File.chmod!(hidden, 0o000)
    on_exit(fn -> File.chmod(hidden, 0o755) end)
    assert ToolVersions.list(root, @entry) == {:error, "1.1.0: permission denied"}
    assert {:error, _} = ToolVersions.prune(root, @entry, "2.0.0")
    assert ToolVersions.complete?(root, @entry, "1.0.0")
  end

  test "a folder it may not change is an error, not a crash", %{root: root} do
    File.chmod!(root, 0o500)
    on_exit(fn -> File.chmod(root, 0o755) end)
    assert {:error, reason} = ToolVersions.prune(root, @entry, "2.0.0")
    assert is_binary(reason)
  end

  test "a tool that was never installed has no versions", %{tmp_dir: dir} do
    assert ToolVersions.list(Path.join(dir, "none"), @entry) == {:ok, []}
    assert ToolVersions.prune(Path.join(dir, "none"), @entry, "2.0.0") == {:ok, []}
  end

  defp plant(root, version, day) do
    entry = Path.join([root, version, @entry])
    File.mkdir_p!(Path.dirname(entry))
    File.write!(entry, "")
    :ok = ToolVersions.mark_complete(Path.join(root, version), version)
    File.touch!(Path.join([root, version, ".install-complete"]), {{2026, 1, day}, {0, 0, 0}})
  end

  defp ps(dir, lines) do
    File.write!(Path.join(dir, "ps.txt"), Enum.map(lines, &[&1, "\n"]))
    script(dir, ~s(cat "#{dir}/ps.txt"))
  end

  defp script(dir, body) do
    path = Path.join(dir, "bin/ps")
    File.write!(path, "#!/bin/sh\n" <> body <> "\n")
    File.chmod!(path, 0o755)
  end
end

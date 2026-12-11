defmodule HalC2.Test.TmpDirTest do
  use ExUnit.Case, async: true

  alias HalC2.Test.TmpDir

  @moduletag :tmp_dir

  test "leaves a short TMPDIR alone" do
    set = Agent.start_link(fn -> [] end) |> elem(1)

    assert :ok =
             TmpDir.ensure_short!(
               os_type: {:unix, :linux},
               current: "/tmp",
               put_env: fn k, v -> Agent.update(set, &[{k, v} | &1]) end,
               cleanup: false
             )

    assert Agent.get(set, & &1) == []
  end

  test "falls back to a short private directory usable by Exile when TMPDIR is too long" do
    long = "/" <> String.duplicate("a", TmpDir.max_dir_bytes() + 10)
    set = Agent.start_link(fn -> [] end) |> elem(1)

    assert {:fallback, dir} =
             TmpDir.ensure_short!(
               os_type: {:unix, :linux},
               current: long,
               bases: ["/tmp"],
               put_env: fn k, v -> Agent.update(set, &[{k, v} | &1]) end,
               cleanup: false
             )

    on_exit(fn -> File.rm_rf(dir) end)

    assert byte_size(dir) <= TmpDir.max_dir_bytes()
    assert File.dir?(dir)
    assert Bitwise.band(File.stat!(dir).mode, 0o777) == 0o700
    assert Agent.get(set, & &1) == [{"TMPDIR", dir}]
  end

  test "raises explaining the socket limit when no short fallback directory can be made", %{
    tmp_dir: dir
  } do
    long = "/" <> String.duplicate("a", TmpDir.max_dir_bytes() + 10)
    missing = Path.join(dir, "does-not-exist")
    too_long_base = Path.join(dir, String.duplicate("b", TmpDir.max_dir_bytes()))
    File.mkdir_p!(too_long_base)

    error =
      assert_raise RuntimeError, fn ->
        TmpDir.ensure_short!(
          os_type: {:unix, :linux},
          current: long,
          bases: [missing, too_long_base],
          put_env: fn _k, _v -> flunk("must not set TMPDIR on failure") end,
          cleanup: false
        )
      end

    assert error.message =~ "TMPDIR is too long for Exile Unix domain sockets"
    assert error.message =~ long
    assert error.message =~ "not a directory"
    assert error.message =~ "path too long"
  end

  test "is a no-op on non-Unix hosts" do
    long = "C:\\" <> String.duplicate("a", TmpDir.max_dir_bytes() + 20)

    assert :ok =
             TmpDir.ensure_short!(
               os_type: {:win32, :nt},
               current: long,
               bases: [],
               put_env: fn _k, _v -> flunk("must not set TMPDIR on Windows") end,
               cleanup: false
             )
  end
end

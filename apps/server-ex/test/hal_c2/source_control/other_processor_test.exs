defmodule HalC2.SourceControl.OtherProcessorTest do
  use ExUnit.Case, async: true

  alias HalC2.SourceControl

  @moduletag :tmp_dir

  defp executable(dir, name, bytes) do
    path = Path.join(dir, name)
    File.write!(path, bytes)
    File.chmod!(path, 0o755)
    path
  end

  test "a binary for another processor is told apart by its header", %{tmp_dir: dir} do
    # A SPARC ELF runs on none of the machines the MC knows, and an ELF on no Mac.
    sparc = <<0x7F, "ELF", 2, 2, 1, 0::8*9, 0, 2, 0, 2>>
    assert SourceControl.built_for_another_processor?(executable(dir, "sparc", sparc))
  end

  test "this machine's own binaries are not", %{tmp_dir: dir} do
    sh = System.find_executable("sh")
    refute SourceControl.built_for_another_processor?(sh)

    # A broken copy of one fails to run, but not for its processor.
    head = File.open!(sh, [:read, :binary], &IO.binread(&1, 64))
    refute SourceControl.built_for_another_processor?(executable(dir, "broken", head))
  end

  test "a universal binary is told apart by its whole table", %{tmp_dir: dir} do
    # PowerPC runs on none of the machines the MC knows.
    arch = fn cpu -> <<cpu::32, 0::32, 0::32, 0::32, 0::32>> end
    ppc = <<0xCAFEBABE::32, 1::32>> <> arch.(18)
    assert SourceControl.built_for_another_processor?(executable(dir, "ppc", ppc))

    # Cut off after its first entry, the table may lack this machine's build.
    cut = <<0xCAFEBABE::32, 2::32>> <> arch.(18)
    refute SourceControl.built_for_another_processor?(executable(dir, "cut", cut))
  end

  test "a script is not", %{tmp_dir: dir} do
    refute SourceControl.built_for_another_processor?(executable(dir, "s", "#!/bin/sh\nexit 1\n"))
  end
end

defmodule HalC2.LogFileTest do
  use ExUnit.Case, async: false
  require Logger

  setup do
    home = Path.join(System.tmp_dir!(), "logfile-#{System.unique_integer([:positive])}")
    previous = Application.get_env(:hal_c2, :home)
    Application.put_env(:hal_c2, :home, {:root, home})

    on_exit(fn ->
      HalC2.LogFile.uninstall()
      Application.put_env(:hal_c2, :home, previous)
      File.rm_rf(home)
    end)

    :ok
  end

  test "a logged line reaches server.log in the state directory" do
    assert String.starts_with?(HalC2.LogFile.path(), HalC2.Paths.state_dir())
    assert :ok = HalC2.LogFile.install()
    assert :ok = HalC2.LogFile.install()

    Logger.warning("log-file-test-marker")
    Logger.flush()
    :logger_std_h.filesync(:hal_c2_log_file)

    assert File.read!(HalC2.LogFile.path()) =~ "log-file-test-marker"
  end
end

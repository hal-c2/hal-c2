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
    HalC2.LogOutput.filesync(:hal_c2_log_file)

    assert File.read!(HalC2.LogFile.path()) =~ "log-file-test-marker"
  end

  test "the file has no ANSI escape codes, whatever the console's colors" do
    {:ok, %{formatter: original}} = :logger.get_handler_config(:default)
    on_exit(fn -> :logger.update_handler_config(:default, :formatter, original) end)

    :ok =
      :logger.update_handler_config(
        :default,
        :formatter,
        Logger.default_formatter(colors: [enabled: true])
      )

    assert :ok = HalC2.LogFile.install()

    Logger.error("log-file-color-marker")
    Logger.flush()
    HalC2.LogOutput.filesync(:hal_c2_log_file)

    contents = File.read!(HalC2.LogFile.path())
    assert contents =~ "log-file-color-marker"
    refute contents =~ "\e["
  end

  describe "console quieting" do
    setup do
      {:ok, default} = :logger.get_handler_config(:default)
      previous_env = System.get_env("HAL_C2_WAIT_FOR_HOME")

      on_exit(fn ->
        :logger.set_handler_config(:default, :level, default.level)

        if previous_env,
          do: System.put_env("HAL_C2_WAIT_FOR_HOME", previous_env),
          else: System.delete_env("HAL_C2_WAIT_FOR_HOME")
      end)

      :ok = :logger.set_handler_config(:default, :level, :all)
      previous_level = Logger.level()
      Logger.configure(level: :info)
      on_exit(fn -> Logger.configure(level: previous_level) end)
      :ok
    end

    test "under a unit the console takes warnings only; the file takes everything" do
      System.put_env("HAL_C2_WAIT_FOR_HOME", "1")
      assert :ok = HalC2.LogFile.install()

      {:ok, %{level: console}} = :logger.get_handler_config(:default)
      {:ok, %{level: file}} = :logger.get_handler_config(:hal_c2_log_file)
      assert console == :warning
      assert file == :all
      assert :logger.compare_levels(:info, console) == :lt
      assert :logger.compare_levels(:warning, console) != :lt

      Logger.info("log-file-info-marker")
      Logger.flush()
      HalC2.LogOutput.filesync(:hal_c2_log_file)
      assert File.read!(HalC2.LogFile.path()) =~ "log-file-info-marker"
    end

    test "outside a unit the console is left as it was" do
      System.delete_env("HAL_C2_WAIT_FOR_HOME")
      assert :ok = HalC2.LogFile.install()
      assert {:ok, %{level: :all}} = :logger.get_handler_config(:default)
    end
  end

  describe "guard" do
    @handler :guard_failure_test

    test "a failed move puts the original handler back" do
      :ok = :logger.add_handler(@handler, :logger_std_h, %{config: %{type: :standard_error}})
      on_exit(fn -> :logger.remove_handler(@handler) end)

      ExUnit.CaptureLog.capture_log(fn ->
        assert {:error, _} = HalC2.LogOutput.guard(@handler, :no_such_handler_module)
      end)

      assert {:ok, %{module: :logger_std_h}} = :logger.get_handler_config(@handler)
    end
  end
end

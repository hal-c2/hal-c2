defmodule HalC2.Test.ClaudeEnvTest do
  use ExUnit.Case, async: false

  alias HalC2.Claude.Provider

  test "the tests read a Claude folder of their own, never the user's" do
    home = System.user_home!()

    for path <- [Provider.config_dir(), Provider.account_file()],
        do: refute(String.starts_with?(path, Path.join(home, ".claude")))

    assert File.dir?(Provider.config_dir())
  end
end

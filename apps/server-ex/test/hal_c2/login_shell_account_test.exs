defmodule HalC2.LoginShellAccountTest do
  use ExUnit.Case, async: true

  alias HalC2.LoginShell

  @dscl "NFSHomeDirectory: /Users/sam\nUserShell: /bin/zsh\n"
  @dscl_wrapped "NFSHomeDirectory:\n /Users/sam jones\nUserShell: /opt/homebrew/bin/fish\n"

  test "dscl output gives the home folder and shell, even when a value wraps" do
    assert %{"NFSHomeDirectory" => "/Users/sam", "UserShell" => "/bin/zsh"} =
             LoginShell.parse_dscl(@dscl)

    assert %{"NFSHomeDirectory" => "/Users/sam jones", "UserShell" => "/opt/homebrew/bin/fish"} =
             LoginShell.parse_dscl(@dscl_wrapped)

    assert LoginShell.parse_dscl("") == %{}
  end

  test "macOS reads the account with dscl and Linux with getent" do
    me = self()

    cmd = fn
      "id", ["-un"], _ -> {"sam\n", 0}
      "id", ["-u"], _ -> {"501\n", 0}
      "dscl", args, _ -> send(me, {:dscl, args}) && {@dscl, 0}
      "getent", ["passwd", "501"], _ -> {"sam:x:501:20:Sam:/home/sam:/bin/bash\n", 0}
    end

    previous = {System.get_env("USER"), System.get_env("LOGNAME")}
    System.delete_env("USER")
    System.delete_env("LOGNAME")

    on_exit(fn ->
      {user, logname} = previous
      if user, do: System.put_env("USER", user)
      if logname, do: System.put_env("LOGNAME", logname)
    end)

    assert LoginShell.account_field(5, {:unix, :darwin}, cmd) == "/Users/sam"
    assert LoginShell.account_field(6, {:unix, :darwin}, cmd) == "/bin/zsh"

    assert_received {:dscl, [".", "-read", "/Users/sam", "NFSHomeDirectory", "UserShell"]}

    assert LoginShell.account_field(5, {:unix, :linux}, cmd) == "/home/sam"
    assert LoginShell.account_field(6, {:unix, :linux}, cmd) == "/bin/bash"

    failing = fn _, _, _ -> {"", 1} end
    assert LoginShell.account_field(5, {:unix, :darwin}, failing) == nil
  end
end

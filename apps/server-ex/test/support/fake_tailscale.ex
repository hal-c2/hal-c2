defmodule HalC2.Test.FakeTailscale do
  @moduledoc """
  The command for `fake_tailscale.py` over a JSON state file, as the
  `:tailscale_command` setting takes it. It names a real interpreter instead of
  the script's `python3` shebang: a version manager's shim on PATH rejects the
  scenario's fake HOME.
  """

  @script Path.expand("fake_tailscale.py", __DIR__)

  def command(state) do
    ["env", "FAKE_TAILSCALE_STATE=#{state}", interpreter(), @script]
  end

  defp interpreter do
    # PATH entries that are shim directories (mise, asdf, pyenv, rtx) are skipped.
    dirs =
      for dir <- String.split(System.get_env("PATH", ""), ":", trim: true),
          not String.contains?(dir, "shims"),
          do: dir

    Enum.find_value(dirs, "python3", fn dir ->
      path = Path.join(dir, "python3")
      File.regular?(path) && path
    end)
  end
end

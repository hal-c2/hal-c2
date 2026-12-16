defmodule HalC2.SourceControl.ToolOutputTest do
  # Swaps the source control CLIs through app env, which every test reads.
  use ExUnit.Case, async: false

  alias HalC2.SourceControl

  @moduletag :tmp_dir

  test "a tool that prints bytes that are not text is reported as valid text", %{tmp_dir: dir} do
    gh = Path.join(dir, "gh")
    File.write!(gh, "#!/bin/sh\nprintf 'bad \\377\\n' >&2\nexit 1\n")
    File.chmod!(gh, 0o755)

    put_app_env(:gh_command, gh)
    missing = Path.join(dir, "missing")
    for exe <- ~w(git jj glab az fj tea), do: put_app_env(:"#{exe}_command", missing)

    {:ok, %{"sourceControlProviders" => providers}} = SourceControl.discover()
    github = Enum.find(providers, &(&1["kind"] == "github"))

    assert %{"status" => "missing", "detail" => %{"_tag" => "Some", "value" => detail}} = github
    assert String.valid?(detail)
    assert detail =~ "bad"
  end

  # Puts back what was there, or nothing: a key left set to nil hides a caller's default.
  defp put_app_env(key, value) do
    previous = Application.fetch_env(:hal_c2, key)
    Application.put_env(:hal_c2, key, value)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:hal_c2, key, value)
        :error -> Application.delete_env(:hal_c2, key)
      end
    end)
  end
end

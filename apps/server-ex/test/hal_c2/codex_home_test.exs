defmodule HalC2.Codex.HomeTest do
  # Where a managed Codex instance runs: its own shadow home, over the home its
  # settings name, never the folder an instance `CODEX_HOME` points at.
  use ExUnit.Case, async: false

  alias HalC2.Codex.{ChatGpt, Home}
  alias HalC2.Settings

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    HalC2.Test.Env.put_app(:home, Path.join(dir, "mc"))
    start_supervised!(Settings)
    :ok
  end

  defp put_instance(config, cli_home) do
    {:ok, _} =
      Settings.put(
        %{
          "providerInstances" => %{
            "codex-work" => %{
              "driver" => "codex",
              "config" => config,
              "environment" => [%{"name" => "CODEX_HOME", "value" => cli_home}]
            }
          }
        },
        elem(Settings.get(), 1)
      )
  end

  test "a managed instance with its own CODEX_HOME signs in in its shadow, over that home",
       %{tmp_dir: dir} do
    cli_home = Path.join(dir, "cli-codex")
    File.mkdir_p!(Path.join(cli_home, "sessions"))
    File.write!(Path.join(cli_home, "auth.json"), "{\"cli\":true}")
    put_instance(%{"setupMode" => "managed"}, cli_home)

    shadow = ChatGpt.home("codex-work")
    assert {:ok, [{"CODEX_HOME", ^shadow}]} = Home.env("codex-work")
    # The shadow shares the CLI home's sessions, but not its login.
    assert {:ok, target} = :file.read_link_all(Path.join(shadow, "sessions"))
    assert to_string(target) == Path.join(cli_home, "sessions")
    refute File.exists?(Path.join(shadow, "auth.json"))
    # Codex gets no CODEX_HOME of the instance's to put over the shadow's.
    refute List.keymember?(Home.instance_env("codex-work"), "CODEX_HOME", 0)
  end

  test "a managed instance signs in in the MC's home even with a shadowHomePath set",
       %{tmp_dir: dir} do
    cli_home = Path.join(dir, "cli-codex")

    put_instance(
      %{"setupMode" => "managed", "shadowHomePath" => Path.join(dir, "old-shadow")},
      cli_home
    )

    # The home `ChatGpt.adopt/3` and `move/1` read and write.
    managed = ChatGpt.home("codex-work")
    assert {:ok, [{"CODEX_HOME", ^managed}]} = Home.env("codex-work")
    refute File.exists?(Path.join(dir, "old-shadow"))
    refute List.keymember?(Home.instance_env("codex-work"), "CODEX_HOME", 0)
  end

  # Regression (upstream #35912): a `shadowHomePath` was made over `~/.codex`, and the
  # instance's `CODEX_HOME` then put Codex back in the shared home, past its shadow.
  test "a shadow home is made over the instance's own CODEX_HOME, and Codex runs in it",
       %{tmp_dir: dir} do
    HalC2.Test.Env.put_system("HOME", Path.join(dir, "user"))
    cli_home = Path.join(dir, "cli-codex")
    shadow = Path.join(dir, "work-shadow")
    put_instance(%{"shadowHomePath" => shadow}, cli_home)

    assert {:ok, [{"CODEX_HOME", ^shadow}]} = Home.env("codex-work")
    assert {:ok, target} = :file.read_link_all(Path.join(shadow, "sessions"))
    assert to_string(target) == Path.join(cli_home, "sessions")
    refute List.keymember?(Home.instance_env("codex-work"), "CODEX_HOME", 0)
  end

  test "an instance on the CLI's login keeps its CODEX_HOME", %{tmp_dir: dir} do
    cli_home = Path.join(dir, "cli-codex")
    put_instance(%{}, cli_home)

    assert {:ok, []} = Home.env("codex-work")
    assert [{"CODEX_HOME", ^cli_home}] = Home.instance_env("codex-work")
  end

  test "an instance's login is in the home it signs in in, else Codex's default one",
       %{tmp_dir: dir} do
    user = Path.join(dir, "user")
    HalC2.Test.Env.put_system("HOME", user)
    HalC2.Test.Env.put_system("CODEX_HOME", "")

    {:ok, _} =
      Settings.put(
        %{
          "providerInstances" => %{
            "codex-work" => %{"driver" => "codex", "config" => %{"homePath" => "~/work"}},
            "codex-shadow" => %{
              "driver" => "codex",
              "config" => %{"homePath" => "~/work", "shadowHomePath" => "~/shadow"}
            }
          }
        },
        elem(Settings.get(), 1)
      )

    homes = for id <- ["codex-work", "codex-shadow", "codex"], do: Home.own_home(id)
    assert homes == [Path.join(user, "work"), Path.join(user, "shadow"), nil]
    assert Home.auth_file("codex-shadow") == Path.join(user, "shadow/auth.json")
    assert Home.auth_file("codex") == Path.join(user, ".codex/auth.json")
  end

  # Regression (#3231): the session scan and thread moves read `~/.codex` for an
  # instance whose settings name its own homePath.
  test "an instance's sessions are in the home its settings name, else Codex's default",
       %{tmp_dir: dir} do
    user = Path.join(dir, "user")
    work = Path.join(dir, "work-codex")
    HalC2.Test.Env.put_system("CODEX_HOME", "")

    {:ok, _} =
      Settings.put(
        %{
          "providerInstances" => %{
            "codex-work" => %{"driver" => "codex", "config" => %{"homePath" => work}}
          }
        },
        elem(Settings.get(), 1)
      )

    assert Home.sessions_home("codex-work", user) == work
    assert Home.sessions_home(nil, user) == Path.join(user, ".codex")
    assert Home.sessions_home("codex-other", user) == Path.join(user, ".codex")
  end

  # Regression: `ChatGpt.home/1` raised from `env/1` when the secrets directory could
  # not be made, instead of answering the error a start refuses with.
  test "a managed instance whose secrets directory cannot be made is an error, not a raise",
       %{tmp_dir: dir} do
    put_instance(%{"setupMode" => "managed"}, Path.join(dir, "cli-codex"))
    File.mkdir_p!(HalC2.Paths.data_dir())
    File.write!(Path.join(HalC2.Paths.data_dir(), "secrets"), "not a directory")

    assert {:error, "Codex shadow home could not be prepared: " <> _} = Home.env("codex-work")
  end
end

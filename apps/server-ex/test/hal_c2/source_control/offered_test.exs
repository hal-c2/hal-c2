defmodule HalC2.SourceControl.OfferedTest do
  @moduledoc "Which hosting providers are offered when a project is added or published."
  # Sets the OS environment Bitbucket's login is read from.
  use ExUnit.Case, async: false

  import HalC2.Test.Env

  alias HalC2.{Projects, Rpc, SecretResolver, Settings, Streams}
  alias HalC2.SourceControl.Offered
  alias HalC2.Test.Mc

  @moduletag :tmp_dir
  @kinds ~w(github gitlab forgejo azure-devops bitbucket)
  @switches "offeredSourceControlProviders"

  setup %{tmp_dir: dir} do
    Mc.start(dir)
    for service <- [Settings, SecretResolver], do: Mc.ensure(service)

    for name <- ~w(EMAIL API_TOKEN API_BASE_URL ACCESS_TOKEN),
        do: delete_system("HAL_C2_BITBUCKET_#{name}")

    :ok
  end

  defp offered do
    for %{"offered" => true, "kind" => kind} <- Offered.mark(Enum.map(@kinds, &%{"kind" => &1})),
        do: kind
  end

  defp save(change) do
    {:ok, %{"settings" => settings, "version" => version}} =
      Rpc.handle("hal-c2.readSettings", %{})

    write = %{"settings" => Map.merge(settings, change), "version" => version}
    reply = Rpc.handle("hal-c2.writeSettings", write)
    SecretResolver.await_idle()
    reply
  end

  defp project(dir, id, remote) do
    root = Path.join(dir, id)
    env = [{"GIT_CONFIG_GLOBAL", "/dev/null"}]
    {_, 0} = System.cmd("git", ["init", "-q", root], env: env)
    {_, 0} = System.cmd("git", ~w(remote add origin) ++ [remote], cd: root, env: env)

    {:ok, _} =
      Projects.mutate(%{
        "type" => "project.create",
        "projectId" => id,
        "title" => id,
        "workspaceRoot" => root,
        "createdAt" => "2026-12-28T10:00:00.000Z"
      })

    :ok = Projects.identify_repository(id)
    :ok = Streams.flush_shell(id)
  end

  test "GitHub alone is offered where nothing else is in use" do
    assert offered() == ["github"]
  end

  test "a host a project is on is offered, until that project is deleted", %{tmp_dir: dir} do
    project(dir, "infra", "git@gitlab.com:acme/infra.git")
    project(dir, "site", "https://codeberg.org/acme/site.git")
    # On no hosting provider the MC knows.
    project(dir, "own", "https://git.example.com/acme/own.git")
    assert offered() == ["github", "gitlab", "forgejo"]

    {:ok, _} = Projects.mutate(%{"type" => "project.delete", "projectId" => "infra"})
    :ok = Streams.flush_shell("infra")
    assert offered() == ["github", "forgejo"]
  end

  test "Bitbucket is offered while a login for it is saved or set for the MC" do
    entry = %{"provider" => "bitbucket", "token" => %{"value" => "saved"}}
    assert {:ok, _} = save(%{"sourceControlHosts" => %{"bitbucket.org" => entry}})
    assert offered() == ["github", "bitbucket"]

    assert {:ok, _} = save(%{"sourceControlHosts" => %{"bitbucket.org" => nil}})
    assert offered() == ["github"]

    put_system("HAL_C2_BITBUCKET_ACCESS_TOKEN", "of-the-environment")
    assert offered() == ["github", "bitbucket"]
  end

  test "the user's switch goes before what is in use", %{tmp_dir: dir} do
    project(dir, "infra", "git@gitlab.com:acme/infra.git")
    switches = %{"github" => false, "gitlab" => false, "azure-devops" => true}
    assert {:ok, _} = save(%{@switches => switches})
    assert offered() == ["azure-devops"]
  end

  test "a switch that is neither on nor off is refused, and one in the file is no choice" do
    for bad <- [%{"gitlab" => "on"}, %{"gitlab" => nil}, ["gitlab"], true] do
      assert {:error, %{"_tag" => "ServerSettingsError"}} = save(%{@switches => bad})
      refute is_map_key(Settings.settings(), @switches)
    end

    {:ok, _} = Settings.update(&Map.put(&1, @switches, %{"gitlab" => "on", "github" => false}))
    assert offered() == []
    # Nor does it stand in the way of saving something else.
    assert {:ok, _} = save(%{"environmentIcon" => "x"})
  end
end

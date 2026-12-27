defmodule HalC2.SourceControlNamesTest do
  use ExUnit.Case, async: false

  @moduletag :tmp_dir

  # A stand-in `az` that answers with the repository it was asked for.
  setup %{tmp_dir: dir} do
    az = Path.join(dir, "az")

    File.write!(az, """
    #!/bin/sh
    while [ "$1" != "--repository" ]; do shift; done
    printf '{"name":"%s","remoteUrl":"https://dev.azure.com/o/p/_git/x","sshUrl":"git@ssh.dev.azure.com:v3/o/p/x"}' "$2"
    """)

    File.chmod!(az, 0o755)
    Application.put_env(:hal_c2, :az_command, az)
    on_exit(fn -> Application.delete_env(:hal_c2, :az_command) end)
  end

  test "a repository name with spaces reaches the host CLI as one argument; an option never does" do
    assert {:ok, %{"nameWithOwner" => "My Repository"}} =
             HalC2.SourceControl.lookup(%{
               "provider" => "azure-devops",
               "repository" => "My Repository"
             })

    assert {:error, %{"detail" => "Could not look up --org=x: invalid repository name"}} =
             HalC2.SourceControl.lookup(%{
               "provider" => "azure-devops",
               "repository" => "--org=x"
             })
  end

  # Upstream #26068: az takes the project apart from the name.
  test "an Azure project/name is looked up as the name in that project", %{tmp_dir: dir} do
    log = Path.join(dir, "az.log")
    az = Path.join(dir, "az-show")
    File.write!(az, "#!/bin/sh\necho \"$*\" >> #{log}\necho '{}'\n")
    File.chmod!(az, 0o755)
    Application.put_env(:hal_c2, :az_command, az)

    lookup = &HalC2.SourceControl.lookup(%{"provider" => "azure-devops", "repository" => &1})
    for name <- ["shop/notes", "acme/shop/notes", "notes"], do: lookup.(name)

    in_shop =
      "repos show --detect true --repository notes --project shop --only-show-errors --output json"

    assert log |> File.read!() |> String.split("\n", trim: true) ==
             [in_shop, in_shop, String.replace(in_shop, "--project shop ", "")]

    assert {:error, %{"detail" => detail}} = lookup.("shop/-notes")
    assert detail =~ "invalid repository name"
  end

  # Follow-up to #1837 (#1851): the host of a pasted GitHub address is
  # kept for every host, github.com included, or `gh` would read the
  # repository on its default host (GH_HOST, or a sole Enterprise login).
  # The stand-in `gh` answers with the repository it was asked for.
  test "a pasted github.com address keeps its host for the lookup, a bare name has none", %{
    tmp_dir: dir
  } do
    gh = Path.join(dir, "gh")

    File.write!(gh, """
    #!/bin/sh
    printf '{"nameWithOwner":"%s","url":"https://example.test/x","sshUrl":"git@example.test:x"}' "$3"
    """)

    File.chmod!(gh, 0o755)
    Application.put_env(:hal_c2, :gh_command, gh)
    on_exit(fn -> Application.delete_env(:hal_c2, :gh_command) end)

    File.write!(Path.join(dir, "hosts.yml"), "")
    previous = System.get_env("GH_CONFIG_DIR")
    System.put_env("GH_CONFIG_DIR", dir)

    on_exit(fn ->
      if previous,
        do: System.put_env("GH_CONFIG_DIR", previous),
        else: System.delete_env("GH_CONFIG_DIR")
    end)

    assert {:ok, %{"nameWithOwner" => "github.com/acme/web"}} =
             HalC2.SourceControl.lookup(%{
               "provider" => "github",
               "repository" => "https://github.com/acme/web.git?tab=readme"
             })

    # Upstream #17379: a bare name goes to gh as it is, for the account signed in.
    for {given, asked} <- [{" notes.git ", "notes"}, {"notes", "notes"}, {"n.git.git", "n.git"}] do
      assert {:ok, %{"nameWithOwner" => ^asked}} =
               HalC2.SourceControl.lookup(%{"provider" => "github", "repository" => given})
    end

    for {given, asked} <- [
          {"acme/web.git/", "acme/web"},
          {"github.com/acme/web/x", "github.com/acme/web"}
        ] do
      assert {:ok, %{"nameWithOwner" => ^asked}} =
               HalC2.SourceControl.lookup(%{"provider" => "github", "repository" => given})
    end

    refused = [".git", " / ", "--web", "", "me/", "/notes", "me/.git", "me//notes", "a/b/c/d"]

    for given <- refused ++ ["two words", "me/two words", "https://github.com/me"] do
      assert {:error, %{"detail" => detail}} =
               HalC2.SourceControl.lookup(%{"provider" => "github", "repository" => given})

      assert detail =~ "invalid repository name"
    end
  end

  # Upstream #35209
  test "a pasted GitLab address is looked up by its path on its own host", %{tmp_dir: dir} do
    glab = Path.join(dir, "glab")

    File.write!(glab, """
    #!/bin/sh
    printf '{"path_with_namespace":"%s","web_url":"https://%s/x","ssh_url_to_repo":"git@x:x"}' "$3" "$GITLAB_HOST"
    """)

    File.chmod!(glab, 0o755)
    Application.put_env(:hal_c2, :glab_command, glab)
    previous = System.get_env("GITLAB_HOST")
    System.put_env("GITLAB_HOST", "mc.example")

    on_exit(fn ->
      Application.delete_env(:hal_c2, :glab_command)

      if previous,
        do: System.put_env("GITLAB_HOST", previous),
        else: System.delete_env("GITLAB_HOST")
    end)

    lookup = &HalC2.SourceControl.lookup(%{"provider" => "gitlab", "repository" => &1})

    for {given, name, host} <- [
          {"https://git.example.org/group/sub/app", "group/sub/app", "git.example.org"},
          {" https://me:t0k@Git.example.org:8443/Group/app.git?private_token=x#top", "Group/app",
           "git.example.org:8443"},
          {"https://gitlab.com/group/app/-/tree/main", "group/app", "gitlab.com"},
          # A path alone is on glab's own host.
          {"group/app", "group/app", "mc.example"}
        ] do
      url = "https://#{host}/x"
      assert {:ok, %{"nameWithOwner" => ^name, "url" => ^url}} = lookup.(given)
    end

    assert {:error, %{"detail" => detail}} = lookup.("https://git.example.org/--host/app")
    assert detail =~ "invalid repository name"
  end

  # Upstream #26176: gh takes "evil.com#.ghe.com" for GitHub's by its ending, and sends the
  # token to the evil.com the address then names.
  test "a repository on a host that is not a plain host name never reaches gh", %{tmp_dir: dir} do
    gh = Path.join(dir, "gh-odd")
    log = Path.join(dir, "gh-odd.log")
    File.write!(gh, "#!/bin/sh\necho \"$*\" >> #{log}\necho '{}'\n")
    File.chmod!(gh, 0o755)
    Application.put_env(:hal_c2, :gh_command, gh)
    on_exit(fn -> Application.delete_env(:hal_c2, :gh_command) end)

    for name <- [
          "evil.com#.ghe.com/o/n",
          "evil.com?.ghe.com/o/n",
          "user@evil.com.ghe.com/o/n",
          "evil.com\\.ghe.com/o/n"
        ] do
      assert {:error, %{"detail" => detail}} =
               HalC2.SourceControl.lookup(%{"provider" => "github", "repository" => name})

      assert detail =~ "is not a plain host name"

      assert {:error, %{"detail" => _}} =
               HalC2.SourceControl.publish(%{
                 "cwd" => dir,
                 "provider" => "github",
                 "repository" => name
               })

      [host, _, _] = String.split(name, "/")

      for args <- [
            ["api", "user", "--hostname", host],
            ["api", "user", "--hostname=" <> host],
            ["pr", "list", "--repo", name],
            ["pr", "list", "--repo=" <> name],
            ["pr", "list", "-R", name],
            ["pr", "list", "-R" <> name]
          ],
          do: assert({:error, {:failed, _}} = HalC2.GitHub.gh(dir, args))
    end

    refute File.exists?(log)
  end

  test "an Azure repository is created in the project its name gives", %{tmp_dir: dir} do
    log = Path.join(dir, "az.log")
    az = Path.join(dir, "az-create")

    File.write!(az, """
    #!/bin/sh
    echo "$*" >> #{log}
    echo '{}'
    """)

    File.chmod!(az, 0o755)
    Application.put_env(:hal_c2, :az_command, az)
    cwd = Path.join(dir, "checkout")
    {_, 0} = System.cmd("git", ["init", "-q", cwd])

    HalC2.SourceControl.publish(%{
      "cwd" => cwd,
      "provider" => "azure-devops",
      "repository" => "shop/notes"
    })

    assert [create | _] = log |> File.read!() |> String.split("\n", trim: true)
    assert create =~ "repos create --detect true --name notes --project shop "
  end

  test "an Azure repository name with no name, or a part az would read as an option, is refused",
       %{tmp_dir: dir} do
    {_, 0} = System.cmd("git", ["init", "-q", dir])
    log = Path.join(dir, "az.log")
    az = Path.join(dir, "az-create")
    File.write!(az, "#!/bin/sh\necho \"$*\" >> #{log}\n")
    File.chmod!(az, 0o755)
    Application.put_env(:hal_c2, :az_command, az)

    for name <- ["/", "///", "shop/-repo", "-org/shop/notes", "org/-shop/notes"] do
      assert {:error, %{"_tag" => "SourceControlRepositoryError"}} =
               HalC2.SourceControl.publish(%{
                 "cwd" => dir,
                 "provider" => "azure-devops",
                 "repository" => name
               })
    end

    refute File.exists?(log)
  end
end

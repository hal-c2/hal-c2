defmodule HalC2.ClaudeSkillsTest do
  use ExUnit.Case, async: true

  alias HalC2.Claude.Skills

  describe "dispatch/2" do
    test "the last known mention runs, earlier ones become /name" do
      names = skills(["review", "ship"])

      assert {"/review the diff, then", "/ship it"} =
               Skills.dispatch("$review the diff, then $ship it", names)

      assert {nil, "/review the diff"} = Skills.dispatch("$review the diff", names)
      assert {"Please", "/review the diff"} = Skills.dispatch("Please $review the diff", names)
    end

    test "amounts, variables, and embedded mentions stay typed" do
      names = skills(["review", "20k"])

      for text <- [
            "echo $HOME",
            "it costs $5",
            "a budget of $10k",
            "a budget of $20k",
            "the price$review is wrong",
            "paid $1_000",
            "about $1e6"
          ] do
        assert Skills.dispatch(text, names) == nil, text
      end
    end

    test "digit-starting names and other currency signs mention" do
      names = skills(["5k-report"])
      assert {nil, "/5k-report for March"} = Skills.dispatch("$5k-report for March", names)
      assert {nil, "/5k-report for March"} = Skills.dispatch("€5k-report for March", names)
    end

    # Upstream #19485: Claude's Skill tool refuses an earlier skill only the user may invoke.
    test "an earlier user-only skill names its instructions once, the dispatched one runs as is" do
      names =
        Map.merge(skills(["review"]), %{
          "interrogate" => %{"path" => "/c/interrogate/SKILL.md", "userInvocationOnly" => true},
          "implement" => %{"path" => "/c/implement/SKILL.md", "userInvocationOnly" => true}
        })

      assert {"/interrogate [The user invoked this skill. Follow the instructions at: /c/interrogate/SKILL.md] then /review then /interrogate then /implement and",
              "/implement the fixes"} =
               Skills.dispatch(
                 "$interrogate then $review then $interrogate then $implement and $implement the fixes",
                 names
               )
    end

    # Upstream #34818: Claude sets a goal only from a prompt that opens with /goal.
    test "a goal stays one text, with its skills named where they stand" do
      names =
        Map.put(skills(["review"]), "ship", %{
          "path" => "/c/ship.md",
          "userInvocationOnly" => true
        })

      assert {nil, "/goal ship the fix using /review"} =
               Skills.dispatch("/goal ship the fix using $review", names)

      assert {nil,
              "/goal /ship [The user invoked this skill. Follow the instructions at: /c/ship.md] after /review for $5"} =
               Skills.dispatch("  /goal $ship after $review for $5 ", names)

      # Only the command itself: a word that starts with it is prose.
      assert {"/goals for", "/review"} = Skills.dispatch("/goals for $review", names)
    end

    test "unknown mentions stay literal among known ones" do
      names = skills(["ship"])

      assert {"Use $review then", "/ship now"} =
               Skills.dispatch("Use $review then $ship now", names)
    end
  end

  defp skills(names), do: Map.new(names, &{&1, %{"name" => &1}})

  describe "frontmatter/1" do
    test "no header is fine; an unreadable one drops the skill" do
      assert {:ok, %{}} = Skills.frontmatter("# Just a body\n")

      assert {:ok, %{"description" => "Reviews"}} =
               Skills.frontmatter("---\ndescription: Reviews\n---\nbody")

      assert :error = Skills.frontmatter("---\nname: [unclosed\n---\nbody")
      assert :error = Skills.frontmatter("---\njust words\n---\nbody")
    end
  end

  describe "decode_lenient/1" do
    test "comments and trailing commas are read" do
      text = """
      {
        // the user's switches
        "skillOverrides": {
          /* review is off */
          "review": "off",
        },
      }
      """

      assert {:ok, %{"skillOverrides" => %{"review" => "off"}}} = Skills.decode_lenient(text)
    end

    test "comment markers inside strings survive" do
      assert {:ok, %{"a" => "not // a comment,"}} =
               Skills.decode_lenient(~s({"a": "not // a comment,"}))
    end

    test "one byte-order mark may come first" do
      assert Skills.decode_lenient("\uFEFF// mine\n{\"a\": 1,}") == {:ok, %{"a" => 1}}
      assert Skills.decode_lenient("\uFEFF\uFEFF{}") == :error
      assert Skills.decode_lenient("{\uFEFF}") == :error
    end

    test "text that is not UTF-8 is refused" do
      assert Skills.decode_lenient(<<"{} // caf", 0xE9, "\n">>) == :error
      assert Skills.decode_lenient(<<0xFF, 0xFE, "{", 0, "}", 0>>) == :error
    end
  end

  describe "discover/2 and skill_overrides/2" do
    setup do
      root =
        Path.join(
          System.tmp_dir!(),
          "hal-c2-claude-skills-#{System.unique_integer([:positive])}"
        )

      on_exit(fn -> File.rm_rf!(root) end)
      {:ok, root: root}
    end

    defp skill(root, relative, body) do
      path = Path.join(root, relative)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, body)
    end

    defp settings(root, relative, overrides) do
      path = Path.join(root, relative)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, JSON.encode!(%{"skillOverrides" => overrides}))
    end

    test "folder name wins, user's skill wins, layers apply low to high", %{root: root} do
      config = Path.join(root, "config")
      project = Path.join(root, "shop")
      skill(config, "skills/review/SKILL.md", "---\nname: Fancy\ndescription: User's own\n---\n")
      skill(project, ".claude/skills/review/SKILL.md", "---\ndescription: Project's\n---\n")
      skill(project, ".agents/skills/agent-only/SKILL.md", "body")

      [review] = Skills.discover("claudeAgent", project, config)
      assert review["name"] == "review"
      assert review["description"] == "User's own"
      assert review["scope"] == "user"
      assert review["enabled"] == true

      settings(config, "settings.json", %{"review" => "off"})
      assert [%{"enabled" => false}] = Skills.discover("claudeAgent", project, config)

      settings(project, ".claude/settings.json", %{"review" => "on"})
      assert [%{"enabled" => true}] = Skills.discover("claudeAgent", project, config)
    end

    # Upstream #26732.
    test "a managed skill wins over the user's and the project's", %{root: root} do
      config = Path.join(root, "config")
      project = Path.join(root, "shop")
      managed = Path.join(root, "policy")
      HalC2.Test.Env.put_app(:claude_managed_settings_path, Path.join(managed, "settings.json"))
      skill(config, "skills/review/SKILL.md", "---\ndescription: User's\n---\n")
      skill(project, ".claude/skills/review/SKILL.md", "---\ndescription: Project's\n---\n")
      assert [%{"description" => "User's"}] = Skills.discover("claudeAgent", project, config)

      skill(managed, ".claude/skills/review/SKILL.md", "---\ndescription: Ours\n---\n")
      assert [%{"description" => "Ours"}] = Skills.discover("claudeAgent", project, config)
    end

    test "a settings file with an unreadable value drops all its overrides", %{root: root} do
      config = Path.join(root, "config")
      settings(config, "settings.json", %{"review" => "off", "other" => "maybe"})
      assert Skills.skill_overrides(config, nil) == %{}
    end
  end

  # Upstream #33341: plugins loaded straight from the folders a variable lists.
  describe "plugins of CLAUDE_CODE_PLUGIN_DIRS" do
    @describetag :tmp_dir

    setup %{tmp_dir: dir} do
      config = Path.join(dir, "config")
      File.mkdir_p!(config)
      {:ok, config: config}
    end

    defp plugin(dir, folder, skill, manifest \\ nil) do
      path = Path.join(dir, folder)
      synced_skill(dir, folder, skill)
      if manifest, do: json(Path.join(path, ".claude-plugin/plugin.json"), manifest)
      path
    end

    defp list(config, dirs, enabled \\ %{}) do
      json(Path.join(config, "settings.json"), %{
        "env" => %{"CLAUDE_CODE_PLUGIN_DIRS" => Enum.join(dirs, ":")},
        "enabledPlugins" => enabled
      })

      offered(config)
    end

    test "are named by their manifest, else their folder", %{tmp_dir: dir, config: config} do
      named = plugin(dir, "named", "qa", %{"name" => "acme"})
      assert list(config, [named, " #{plugin(dir, "plain", "lint")} "]) == ~w(acme:qa plain:lint)
    end

    test "a folder of plugins gives those with a manifest", %{tmp_dir: dir, config: config} do
      bundle = Path.join(dir, "bundle")
      plugin(bundle, "tools", "fmt", %{"name" => "tools"})
      plugin(bundle, "loose", "ignored")
      assert list(config, [bundle, Path.join(dir, "none")]) == ["tools:fmt"]
    end

    test "a relative folder is skipped", %{tmp_dir: dir, config: config} do
      plugin(dir, "plain", "lint")
      assert list(config, [Path.relative_to_cwd(Path.join(dir, "plain")), ""]) == []
    end

    test "the settings turn one on or off, else its manifest", %{tmp_dir: dir, config: config} do
      muted = plugin(dir, "muted", "a")
      quiet = plugin(dir, "quiet", "b", %{"defaultEnabled" => false})
      assert list(config, [muted, quiet]) == ["muted:a"]
      enabled = %{"muted@inline" => false, "quiet@inline" => true}
      assert list(config, [muted, quiet], enabled) == ["quiet:b"]
    end

    test "one stands in for the installed plugin of its name", %{tmp_dir: dir, config: config} do
      installed = plugin(dir, "installed", "old")

      json(Path.join(config, "plugins/installed_plugins.json"), %{
        "plugins" => %{"acme@market" => [%{"installPath" => installed}]}
      })

      enabled = %{"acme@market" => true}
      assert list(config, [], enabled) == ["acme:old"]
      own = plugin(dir, "own", "qa", %{"name" => "Acme"})
      assert list(config, [own], enabled) == ["Acme:qa"]
    end
  end

  describe "plugins synced from claude.ai" do
    @describetag :tmp_dir

    @org "11111111-1111-4111-8111-111111111111"
    @account "22222222-2222-4222-8222-222222222222"

    setup %{tmp_dir: dir} do
      for {name, value} <- [{"CLAUDE_CONFIG_DIR", dir}, {"CLAUDE_CODE_OAUTH_TOKEN", nil}] do
        previous = System.get_env(name)
        if value, do: System.put_env(name, value), else: System.delete_env(name)

        on_exit(fn ->
          if previous, do: System.put_env(name, previous), else: System.delete_env(name)
        end)
      end

      synced = Path.join(dir, "plugins/synced")
      bucket = Path.join(synced, "#{@org}_#{@account}")

      json(Path.join(dir, ".claude.json"), %{
        "oauthAccount" => %{"organizationUuid" => @org, "accountUuid" => @account}
      })

      for folder <- ~w(notes~g2 local off again .hidden),
          do: synced_skill(bucket, folder, "a")

      json(Path.join(bucket, "local/.claude-plugin/plugin.json"), %{"name" => "Acme"})
      json(Path.join(bucket, "again/.claude-plugin/plugin.json"), %{"name" => "Notes"})

      json(Path.join(bucket, "manifest.json"), %{
        "plugins" => [
          %{"name" => "notes", "generation" => 2},
          %{"name" => "local"},
          %{"name" => "off"},
          %{"name" => "again"},
          %{"name" => ".hidden"}
        ]
      })

      File.write!(Path.join(synced, ".bucket-#{@org}_#{@account}"), "")

      json(Path.join(dir, "plugins/installed_plugins.json"), %{
        "plugins" => %{"acme@market" => [%{"installPath" => Path.join(dir, "none")}]}
      })

      enabled = %{"acme@market" => true, "off@synced" => false}
      json(Path.join(dir, "settings.json"), %{"enabledPlugins" => enabled})
      {:ok, enabled: enabled}
    end

    defp json(path, value) do
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, JSON.encode!(value))
    end

    defp synced_skill(bucket, folder, name) do
      path = Path.join([bucket, folder, "skills", name, "SKILL.md"])
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, "Do it.\n")
    end

    defp offered(dir), do: Enum.map(Skills.discover("claudeAgent", nil, dir), & &1["name"])

    # `local` is named like an installed plugin, `off` is switched off, `again` repeats
    # `notes` and `.hidden` is no plugin's folder.
    test "one plugin per name is offered, from its current generation", %{tmp_dir: dir} do
      assert offered(dir) == ["notes:a"]
    end

    test "none without the account's folder marked in use", %{tmp_dir: dir} do
      File.rm!(Path.join(dir, "plugins/synced/.bucket-#{@org}_#{@account}"))
      assert offered(dir) == []
    end

    test "none once syncing is turned off", %{tmp_dir: dir, enabled: enabled} do
      json(Path.join(dir, "settings.json"), %{
        "enabledPlugins" => enabled,
        "syncClaudeAiPlugins" => false
      })

      assert offered(dir) == []
    end
  end

  describe "bypass_permissions/2" do
    @describetag :tmp_dir

    test "a blank settings file is no layer, a broken one is unreadable", %{tmp_dir: dir} do
      config = Path.join(dir, "config")
      project = Path.join(dir, "project")
      File.mkdir_p!(config)
      File.mkdir_p!(Path.join(project, ".claude"))
      local = Path.join([project, ".claude", "settings.local.json"])

      for blank <- ["", "  \n\t\n"] do
        File.write!(local, blank)
        assert Skills.bypass_permissions(config, project) == :allowed
      end

      File.write!(local, "{ \"permissions\": ")
      assert Skills.bypass_permissions(config, project) == :unreadable

      File.write!(local, ~s({"permissions": {"disableBypassPermissionsMode": "disable"}}))
      assert Skills.bypass_permissions(config, project) == :disabled
    end

    test "without a config folder only the organisation's policy counts", %{tmp_dir: dir} do
      managed = Path.join(dir, "managed-settings.json")
      HalC2.Test.Env.put_app(:claude_managed_settings_path, managed)
      assert Skills.bypass_permissions(nil, nil) == :allowed

      File.write!(managed, ~s({"permissions": {"disableBypassPermissionsMode": "disable"}}))
      assert Skills.bypass_permissions(nil, nil) == :disabled
      assert Skills.auto_mode(nil, nil) == :allowed
    end

    # A link in a repository may lead to a file that reads without end.
    test "settings that lead to a device are unreadable, not read", %{tmp_dir: dir} do
      File.mkdir_p!(Path.join(dir, ".claude"))
      File.ln_s!("/dev/zero", Path.join([dir, ".claude", "settings.json"]))
      assert Skills.bypass_permissions(Path.join(dir, "config"), dir) == :unreadable
    end

    test "a permissions value that is not a map turns nothing off" do
      for settings <- [
            %{"permissions" => "x"},
            %{"permissions" => []},
            %{"permissions" => 5},
            %{"permissions" => %{"disableBypassPermissionsMode" => false}},
            %{},
            nil
          ] do
        refute Skills.bypass_disabled_in?(settings), inspect(settings)
      end

      assert Skills.bypass_disabled_in?(%{
               "permissions" => %{"disableBypassPermissionsMode" => "disable"}
             })
    end
  end

  describe "auto_mode/2" do
    @describetag :tmp_dir

    test "any layer turns Auto off, at its top level or under permissions", %{tmp_dir: dir} do
      config = Path.join(dir, "config")
      project = Path.join(dir, "project")
      File.mkdir_p!(config)
      File.mkdir_p!(Path.join(project, ".claude"))
      local = Path.join([project, ".claude", "settings.local.json"])
      remote = Path.join(config, "remote-settings.json")

      File.write!(local, ~s({"permissions": {"disableBypassPermissionsMode": "disable"}}))
      assert Skills.auto_mode(config, project) == :allowed

      for off <- [
            ~s({"disableAutoMode": "disable"}),
            ~s({"permissions": {"disableAutoMode": "disable"}})
          ] do
        File.write!(remote, off)
        assert Skills.auto_mode(config, project) == :disabled
        assert Skills.bypass_permissions(config, project) == :disabled
      end

      File.write!(remote, ~s({"disableAutoMode": false}))
      assert Skills.auto_mode(config, project) == :allowed
    end
  end
end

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

    test "a settings file with an unreadable value drops all its overrides", %{root: root} do
      config = Path.join(root, "config")
      settings(config, "settings.json", %{"review" => "off", "other" => "maybe"})
      assert Skills.skill_overrides(config, nil) == %{}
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

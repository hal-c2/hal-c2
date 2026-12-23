defmodule HalC2.ClaudeAgentFilesTest do
  # The model a subagent's agent file names, and which of several files counts.
  use ExUnit.Case, async: false

  alias HalC2.Claude.AgentFiles

  @moduletag :tmp_dir
  @instance "claudeAgent"
  @variables ~w(CLAUDE_CONFIG_DIR CLAUDE_CODE_SUBAGENT_MODEL CLAUDE_CODE_SUBAGENT_MODEL_FORCE)

  setup %{tmp_dir: dir} do
    before = Map.new(@variables, &{&1, System.get_env(&1)})
    on_exit(fn -> System.put_env(before) end)
    for name <- @variables, do: System.delete_env(name)

    Application.put_env(:hal_c2, :home, Path.join(dir, "mc"))
    start_supervised!(HalC2.Settings)

    home = Path.join(dir, "claude-home")
    System.put_env("CLAUDE_CONFIG_DIR", home)
    root = Path.join(dir, "repo")
    cwd = Path.join(root, "apps/web")
    for path <- [home, Path.join(root, ".git"), cwd], do: File.mkdir_p!(path)
    %{home: home, root: root, cwd: cwd}
  end

  defp agent(folder, file, name, model) do
    path = Path.join([folder, "agents", file])
    File.mkdir_p!(Path.dirname(path))

    header =
      ["name: #{name}", "description: Helps"] ++ if(model, do: ["model: #{model}"], else: [])

    File.write!(path, Enum.join(["---"] ++ header ++ ["---", "Help."], "\n"))
    path
  end

  defp model(cwd, input \\ %{}),
    do: AgentFiles.model(@instance, cwd, Map.merge(%{"subagent_type" => "reviewer"}, input))

  test "the closest of the project's files counts, then the user's", context do
    %{home: home, root: root, cwd: cwd} = context
    assert model(cwd) == nil

    agent(home, "mine.md", "reviewer", "opus")
    assert model(cwd) == "opus"

    # Found by the name in its header, wherever it stands in the folder.
    agent(Path.join(root, ".claude"), "team/any.md", "reviewer", "sonnet")
    assert model(cwd) == "sonnet"

    agent(Path.join(cwd, ".claude"), "web.md", "reviewer", "haiku")
    assert model(cwd) == "haiku"
    assert model(root) == "sonnet"

    # The project's files are not Claude's to read.
    assert model(nil) == "opus"
  end

  test "a file outside the repository, or of another agent, says nothing", context do
    agent(Path.join(context.tmp_dir, ".claude"), "outside.md", "reviewer", "haiku")
    agent(Path.join(context.root, ".claude"), "reviewer.md", "writer", "haiku")
    assert model(context.cwd) == nil
  end

  test "the launch's own model wins over the file, and the variable over neither", context do
    agent(Path.join(context.cwd, ".claude"), "a.md", "reviewer", "haiku")
    System.put_env("CLAUDE_CODE_SUBAGENT_MODEL", "sonnet")

    assert model(context.cwd, %{"model" => "opus"}) == "opus"
    assert model(context.cwd) == "haiku"
    assert model(context.cwd, %{"subagent_type" => "other"}) == "sonnet"
    assert AgentFiles.model(@instance, context.cwd, %{}) == "sonnet"

    System.put_env("CLAUDE_CODE_SUBAGENT_MODEL_FORCE", "1")
    assert model(context.cwd, %{"model" => "opus"}) == "sonnet"
  end

  test "an agent that inherits its model names none", context do
    agent(context.home, "mine.md", "reviewer", "opus")
    agent(Path.join(context.cwd, ".claude"), "a.md", "reviewer", "inherit")
    assert model(context.cwd) == nil
  end

  test "a project's links are not followed, the user's are", context do
    elsewhere = agent(Path.join(context.tmp_dir, "elsewhere"), "a.md", "reviewer", "haiku")
    project = Path.join(context.root, ".claude/agents")
    File.mkdir_p!(project)
    File.ln_s!(elsewhere, Path.join(project, "linked.md"))
    File.ln_s!(Path.dirname(elsewhere), Path.join(project, "folder"))
    assert model(context.cwd) == nil

    File.rm_rf!(project)
    File.ln_s!(Path.dirname(elsewhere), project)
    assert model(context.cwd) == nil

    File.ln_s!(Path.dirname(elsewhere), Path.join(context.home, "agents"))
    assert model(context.cwd) == "haiku"
  end

  test "a header that does not end within the size read names nothing", context do
    path = Path.join([context.cwd, ".claude", "agents", "big.md"])
    File.mkdir_p!(Path.dirname(path))
    filler = String.duplicate("x", 70_000)
    File.write!(path, "---\nname: reviewer\nmodel: haiku\ndescription: #{filler}\n---\nHelp.\n")
    assert model(context.cwd) == nil

    # What follows a header may be as long as it likes.
    File.write!(path, "---\nname: reviewer\nmodel: haiku\n---\n#{filler}")
    assert model(context.cwd) == "haiku"
  end

  test "a file that is not text, or whose header is none, names nothing", context do
    path = Path.join([context.cwd, ".claude", "agents", "odd.md"])
    File.mkdir_p!(Path.dirname(path))

    for text <- [
          <<"---\nname: reviewer\nmodel: ", 255, "\n---\n">>,
          "---\nname: reviewer\nmodel: #{String.duplicate("x", 300)}\n---\n",
          "---\n- reviewer\n---\n",
          "---\nname: [\n---\n",
          ""
        ] do
      File.write!(path, text)
      assert model(context.cwd) == nil
    end

    # Reading stops in the middle of a character.
    File.write!(
      path,
      "---\nname: reviewer\nmodel: haiku\n---\nx" <> String.duplicate("é", 40_000)
    )

    assert model(context.cwd) == "haiku"
  end

  test "a folder of more files than are looked at is given up on", context do
    folder = Path.join(context.cwd, ".claude/agents")
    File.mkdir_p!(folder)
    for n <- 1..1_000, do: File.write!(Path.join(folder, "a#{n}.txt"), "")
    agent(Path.join(context.cwd, ".claude"), "z.md", "reviewer", "haiku")
    assert model(context.cwd) == nil
  end
end

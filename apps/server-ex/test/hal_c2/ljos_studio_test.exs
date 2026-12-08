for file <- ~w(design.ex client.ex ljos_studio.ex),
    do: Code.require_file("../../../../plugins/ljos-studio/mc/#{file}", __DIR__)

defmodule HalC2.LjosStudioTest do
  @moduledoc """
  The Ljós Studio plugin's parts (`plugins/ljos-studio/mc`): the tokens read from
  a `DESIGN.md`, the exports read from `build/`, the server each agent session
  gets, and a short MCP session with Studio, here the fake `studio`
  (`test/support/fake_studio.py`). The plugin host, the connectors and the page's
  calls end to end are covered by `features/plugins/ljos-studio.feature`.
  """
  use ExUnit.Case, async: true

  alias HalC2Plugins.LjosStudio
  alias HalC2Plugins.LjosStudio.Client
  alias HalC2Plugins.LjosStudio.Design

  @fake Path.expand("../support/fake_studio.py", __DIR__)

  defp studio!(dir) do
    path = Path.join(dir, "studio")
    File.write!(path, "#!/bin/sh\nexec python3 -I #{@fake} \"$@\"\n")
    File.chmod!(path, 0o755)
    path
  end

  test "the package reads" do
    dir = Path.expand("../../../../plugins/ljos-studio", __DIR__)
    assert {:ok, manifest, sources, _hash} = HalC2.Plugins.Package.read(dir)
    assert manifest.id == "ljos-studio"

    assert Enum.sort(Enum.map(sources, &Path.basename/1)) == [
             "client.ex",
             "design.ex",
             "ljos_studio.ex"
           ]
  end

  describe "DESIGN.md tokens" do
    test "each row naming a token in backticks is a token under the heading above its table" do
      text = """
      # Design

      ## Colors

      | Token | Light | Dark | CSS variable |
      | --- | :---: | --- | --- |
      | `Colors.primary` | `#4f46e5` | #818cf8 | `--colors-primary` |
      | Not a token | #000 | #fff | |

      Some prose ends the table.

      ## Spacing
      | Token | Value |
      |---|---|
      | `Spacing.md` | 16 |
      | `Spacing.lg` | |
      """

      assert {groups, 3} = Design.parse(text)

      assert groups == [
               %{
                 "group" => "Colors",
                 "tokens" => [
                   %{
                     "name" => "Colors.primary",
                     "values" => [
                       %{"label" => "Light", "value" => "#4f46e5"},
                       %{"label" => "Dark", "value" => "#818cf8"}
                     ]
                   }
                 ]
               },
               %{
                 "group" => "Spacing",
                 "tokens" => [
                   %{
                     "name" => "Spacing.md",
                     "values" => [%{"label" => "Value", "value" => "16"}]
                   },
                   %{"name" => "Spacing.lg", "values" => []}
                 ]
               }
             ]
    end

    test "a table with no heading above it is Tokens, and text with no tables has none" do
      assert {[%{"group" => "Tokens"}], 1} =
               Design.parse("| Name | Value |\n|---|---|\n| `a` | 1 |")

      assert {[], 0} = Design.parse("# Design\n\nNo tables here.\n")
    end

    @tag :tmp_dir
    test "a project without DESIGN.md has no tokens", %{tmp_dir: dir} do
      assert Design.tokens(dir) == nil
      File.write!(Path.join(dir, "DESIGN.md"), "| Token | Value |\n|---|---|\n| `a` | 1 |\n")
      File.write!(Path.join(dir, "tokens.css"), ":root {}")
      assert %{"tokensCss" => true, "more" => false, "groups" => [_]} = Design.tokens(dir)
    end
  end

  describe "exports" do
    @tag :tmp_dir
    test "only the ten newest exports are listed", %{tmp_dir: dir} do
      for n <- 1..12 do
        folder = Path.join(dir, "build/site-#{n}")
        File.mkdir_p!(folder)
        manifest = Path.join(folder, "ljos-site.json")
        File.write!(manifest, JSON.encode!(%{"target" => "site-#{n}", "files" => []}))
        File.touch!(manifest, 1_900_000_000 + n)
      end

      assert Enum.map(Design.exports(dir), & &1["target"]) ==
               Enum.map(12..3//-1, &"site-#{&1}")
    end

    @tag :tmp_dir
    test "a broken manifest among the newest gives its place to an older export",
         %{tmp_dir: dir} do
      for n <- 1..11 do
        folder = Path.join(dir, "build/site-#{n}")
        File.mkdir_p!(folder)
        manifest = Path.join(folder, "ljos-site.json")
        File.write!(manifest, JSON.encode!(%{"target" => "site-#{n}", "files" => []}))
        File.touch!(manifest, 1_900_000_000 + n)
      end

      File.mkdir_p!(Path.join(dir, "build/broken"))
      File.write!(Path.join(dir, "build/broken/ljos-bundle.json"), "{not json")
      File.touch!(Path.join(dir, "build/broken/ljos-bundle.json"), 2_000_000_000)

      assert Enum.map(Design.exports(dir), & &1["target"]) ==
               Enum.map(11..2//-1, &"site-#{&1}")
    end

    @tag :tmp_dir
    test "each folder of build/ with a manifest is an export, newest first", %{tmp_dir: dir} do
      deck = Path.join(dir, "build/pdf")
      site = Path.join(dir, "build/site")
      File.mkdir_p!(deck)
      File.mkdir_p!(site)
      File.mkdir_p!(Path.join(dir, "build/stray"))
      File.mkdir_p!(Path.join(dir, "build/broken"))

      File.write!(
        Path.join(deck, "ljos-deck.json"),
        JSON.encode!(%{
          "format" => "ljos-deck",
          "target" => "pdf",
          "entry" => "Main.qml",
          "files" => [%{"path" => "deck.pdf"}],
          "slides" => [%{}, %{}]
        })
      )

      File.write!(
        Path.join(site, "ljos-site.json"),
        JSON.encode!(%{"entry" => "Site.qml", "files" => [1, 2, 3]})
      )

      File.write!(Path.join(dir, "build/broken/ljos-bundle.json"), "{not json")
      File.touch!(Path.join(deck, "ljos-deck.json"), 2_000_000_000)
      File.touch!(Path.join(site, "ljos-site.json"), 1_900_000_000)

      assert [pdf, site] = Design.exports(dir)

      assert pdf == %{
               "target" => "pdf",
               "path" => "build/pdf",
               "entry" => "Main.qml",
               "at" => 2_000_000_000_000,
               "files" => 1,
               "deck" => "deck.pdf",
               "slides" => 2
             }

      assert %{
               "target" => "site",
               "path" => "build/site",
               "files" => 3,
               "deck" => nil,
               "slides" => nil
             } = site
    end
  end

  describe "the server each agent session gets" do
    @tag :tmp_dir
    test "is studio --mcp with the setting's capabilities, in the thread's folder", %{
      tmp_dir: dir
    } do
      studio = studio!(dir)
      settings = %{"studioProgram" => studio, "agentAccess" => "inspect"}

      assert [
               %{
                 "name" => "ljos-studio",
                 "command" => ^studio,
                 "args" => ["--mcp", "--caps", "inspect", ^dir]
               }
             ] =
               LjosStudio.mcp_servers(%{cwd: dir, settings: settings})

      # An access the plugin does not offer is the default; a ljos program is passed on.
      settings = %{
        "studioProgram" => studio,
        "agentAccess" => "everything",
        "ljosProgram" => studio
      }

      assert [%{"args" => ["--mcp", "--caps", "inspect,mutate,fs,run", "--ljos", ^studio, ^dir]}] =
               LjosStudio.mcp_servers(%{cwd: dir, settings: settings})
    end

    @tag :tmp_dir
    test "is none without Studio, or without a folder to start it in", %{tmp_dir: dir} do
      studio = studio!(dir)

      assert LjosStudio.mcp_servers(%{
               cwd: dir,
               settings: %{"studioProgram" => Path.join(dir, "gone")}
             }) == []

      assert LjosStudio.mcp_servers(%{
               cwd: Path.join(dir, "gone"),
               settings: %{"studioProgram" => studio}
             }) == []

      assert LjosStudio.mcp_servers(%{cwd: nil, settings: %{"studioProgram" => studio}}) == []
    end
  end

  describe "a session with Studio" do
    @tag :tmp_dir
    test "answers each call in order, a refusal in Studio's words", %{tmp_dir: dir} do
      studio = studio!(dir)
      File.write!(Path.join(dir, "Main.qml"), "Item {}")

      assert {:ok,
              [
                {:ok, %{"documents" => ["Main.qml"]}},
                {:ok, %{"comments" => []}},
                {:error, refusal}
              ]} =
               Client.run(
                 studio,
                 ["--mcp", "--caps", "inspect", dir],
                 [
                   {"project_open", %{}},
                   {"review", %{"action" => "list"}},
                   {"export", %{"entry" => "Main.qml", "target" => "pdf"}}
                 ],
                 30_000
               )

      assert refusal =~ "fs and run"
    end

    @tag :tmp_dir
    test "a program that is no Studio is an error in words", %{tmp_dir: dir} do
      program = Path.join(dir, "studio")
      File.write!(program, "#!/bin/sh\nexit 3\n")
      File.chmod!(program, 0o755)

      assert {:error, message} =
               Client.run(program, ["--mcp", dir], [{"project_open", %{}}], 30_000)

      assert is_binary(message)
    end

    # A Studio that stopped reading ends the port with :epipe on the next write,
    # which used to end the caller with it (a flake of the test above).
    @tag :tmp_dir
    test "a Studio that stops reading is an error, and the caller lives on", %{tmp_dir: dir} do
      program = Path.join(dir, "studio")

      File.write!(program, """
      #!/bin/sh
      exec 0<&-
      echo '{"jsonrpc":"2.0","id":"ping-1","method":"ping"}'
      sleep 1
      """)

      File.chmod!(program, 0o755)

      assert {:error, "Studio stopped" <> _} =
               Client.run(program, ["--mcp", dir], [{"project_open", %{}}], 30_000)

      assert Process.info(self(), :trap_exit) == {:trap_exit, false}
      refute_received {:EXIT, _, _}
    end
  end
end

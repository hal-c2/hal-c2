defmodule HalC2.ProjectNameInTitleTest do
  use ExUnit.Case, async: true

  import HalC2.TextGeneration.ProjectName, only: [leave_out: 2]

  test "the name goes, with what tied it to the title" do
    for {title, left} <- [
          {"FireForge source mode patches", "Source mode patches"},
          {"Fix fireforge source mode", "Fix source mode"},
          {"Fix FireForge's patch loader", "Fix patch loader"},
          {"FireForge: source mode", "Source mode"},
          {"[FireForge] Source mode", "Source mode"},
          {"Source mode patches (FireForge)", "Source mode patches"},
          {"Source mode patches - FireForge", "Source mode patches"},
          {"Source mode patches in the FireForge", "Source mode patches"}
        ],
        do: assert({title, leave_out(title, "FireForge")} == {title, left})
  end

  test "a title that needs the name keeps it" do
    for title <- [
          "FireForge",
          "Fix FireForge",
          "Rename FireForge to Forge",
          "Compare FireForge with Forge",
          "FireForge and Unity interop",
          "Why FireForge fails on boot",
          "Fix src/FireForge/patch.ex",
          "Fix FireForge.json parsing",
          "Publish fireforge-cli to npm"
        ],
        do: assert(leave_out(title, "FireForge") == title)
  end

  test "an ordinary word is not taken for the project's name" do
    assert leave_out("Fix web socket reconnects", "web") == "Fix web socket reconnects"
    assert leave_out("Write release notes page", "Release notes") == "Write release notes page"
    assert leave_out("Fix source mode", nil) == "Fix source mode"
    assert leave_out("Fix source mode", " ") == "Fix source mode"
  end

  test "a name with signs in it is matched as it is written" do
    assert leave_out("Fix hal-c2 sidebar order", "hal-c2") == "Fix sidebar order"
    assert leave_out("Fix hal-c2-site sidebar order", "hal-c2") == "Fix hal-c2-site sidebar order"
    assert leave_out("Fix exampleXcom sidebar order", "example.com") =~ "exampleXcom"
  end
end

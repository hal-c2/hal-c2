defmodule HalC2.CodexPermissionsTest do
  # What an approval of Codex's request for extra permissions says, and that it grants that
  # and no more.
  use ExUnit.Case, async: true

  alias HalC2.Codex.Permissions

  @allows "Approving allows this until the turn ends:"
  @nothing %{"permissions" => %{}, "scope" => "turn"}

  test "the network is granted when it is asked for" do
    asked = %{"network" => %{"enabled" => true}, "fileSystem" => nil}

    assert Permissions.read(asked) == %{
             kind: "permission",
             text: "#{@allows}\n- use the network",
             grant: %{"network" => %{"enabled" => true}}
           }
  end

  test "each file entry is named, and granted as it was asked for" do
    files = %{
      "globScanMaxDepth" => 3,
      "entries" => [
        entry("read", %{"type" => "path", "path" => "/data"}),
        entry("write", %{"type" => "glob_pattern", "pattern" => "/w/**/*.md"}),
        entry("deny", %{"type" => "path", "path" => "/data/keys"})
      ],
      # Codex does not read these when there are entries, so they are not granted.
      "read" => ["/unseen"],
      "write" => nil
    }

    assert %{kind: "file-change", text: text, grant: grant} = read_files(files)

    assert text ==
             """
             #{@allows}
             - read /data
             - read and write files matching /w/**/*.md
             - no access to /data/keys
             - patterns are looked for 3 folders deep\
             """

    assert grant == %{"fileSystem" => Map.take(files, ["entries", "globScanMaxDepth"])}
  end

  test "a pattern looked for one folder deep says so in the singular" do
    entries = [entry("read", %{"type" => "glob_pattern", "pattern" => "/w/*.md"})]
    files = %{"entries" => entries, "globScanMaxDepth" => 1}

    assert %{text: text, grant: %{"fileSystem" => ^files}} = read_files(files)
    assert text =~ "- patterns are looked for 1 folder deep"
  end

  test "the lists of an older Codex are named and granted alike" do
    files = %{"read" => ["/a"], "write" => ["/b"], "entries" => nil}
    assert %{kind: "file-change", text: text, grant: grant} = read_files(files)
    assert text == "#{@allows}\n- read /a\n- read and write /b"
    assert grant == %{"fileSystem" => %{"read" => ["/a"], "write" => ["/b"]}}

    assert %{kind: "file-read", grant: %{"fileSystem" => %{"read" => ["/a"]}}} =
             read_files(%{"read" => ["/a"], "write" => nil})
  end

  test "a place Codex has a name for is said in words" do
    for {value, said} <- [
          {%{"kind" => "root"}, "every file on the machine"},
          {%{"kind" => "minimal"}, "the system files that programs need"},
          {%{"kind" => "tmpdir"}, "the folder for temporary files"},
          {%{"kind" => "slash_tmp"}, "/tmp"},
          {%{"kind" => "project_roots"}, "the project's folder"},
          {%{"kind" => "project_roots", "subpath" => nil}, "the project's folder"},
          {%{"kind" => "project_roots", "subpath" => "docs"}, "docs in the project's folder"},
          {%{"kind" => "current_working_directory"}, "the project's folder"}
        ] do
      files = %{"entries" => [entry("write", %{"type" => "special", "value" => value})]}
      assert %{text: text, grant: %{"fileSystem" => ^files}} = read_files(files)
      assert text == "#{@allows}\n- read and write #{said}"
    end
  end

  test "a part that is not understood is said so and not granted" do
    path = %{"type" => "path", "path" => "/a"}

    for files <- [
          %{"entries" => [entry("read", path)], "aFieldCodexAddsLater" => true},
          %{"entries" => [entry("read", path), entry("execute", path)]},
          %{"entries" => [Map.put(entry("read", path), "until", "later")]},
          %{"entries" => [entry("read", Map.put(path, "follow", true))]},
          %{"entries" => [entry("read", %{"type" => "glob", "value" => "/a"})]},
          %{"entries" => [entry("read", special(%{"kind" => "unknown", "path" => ":x"}))]},
          %{"entries" => [entry("read", special(%{"kind" => "root", "subpath" => "a"}))]},
          %{"entries" => [entry("read", special(%{"kind" => "project_roots", "subpath" => 1}))]},
          %{"entries" => [entry("read", special("root"))]},
          %{"entries" => ["/a"]},
          %{"entries" => "/a"},
          %{"entries" => [entry("read", path)], "globScanMaxDepth" => 0},
          %{"read" => "/a"},
          %{"read" => [""]},
          %{"write" => [%{}]},
          ["/a"],
          true
        ] do
      assert %{kind: "permission", text: text, grant: grant} = read_files(files)
      assert grant == %{}, "granted #{inspect(files)}"

      assert text ==
               "Approving allows nothing.\nHAL-C2 does not understand the \"fileSystem\" part " <>
                 "of this request, so approving does not allow it."
    end

    # What is understood beside it is still granted.
    asked = %{
      "aPartCodexAddsLater" => %{"enabled" => true},
      "network" => %{"enabled" => true}
    }

    assert %{text: text, grant: grant} = Permissions.read(asked)
    assert grant == %{"network" => %{"enabled" => true}}

    assert text ==
             "#{@allows}\n- use the network\nHAL-C2 does not understand the " <>
               "\"aPartCodexAddsLater\" part of this request, so approving does not allow it."
  end

  test "network access that is more than on or off is not granted" do
    for network <- [%{"enabled" => true, "hosts" => ["a"]}, %{"enabled" => "yes"}, true] do
      assert %{text: text, grant: grant} = Permissions.read(%{"network" => network})
      assert grant == %{}
      assert text =~ "does not understand the \"network\" part"
    end
  end

  test "more files than the approval can show are not granted" do
    paths = for n <- 1..20, do: "/a/#{n}"
    assert %{grant: %{"fileSystem" => %{"read" => ^paths}}} = read_files(%{"read" => paths})

    for paths <- [["/a/21" | paths], ["/" <> String.duplicate("a", 2_000)]] do
      assert %{kind: "permission", text: text, grant: grant} = read_files(%{"read" => paths})
      assert grant == %{}
      assert text =~ "Approving allows nothing."
      assert text =~ "names #{length(paths)} files and folders, more than fits here"
    end
  end

  test "a path cannot pass for another line or hide a character" do
    assert %{text: text} = read_files(%{"read" => ["/a\n- use the network", "/b\u202Ec"]})
    assert text == "#{@allows}\n- read /a\\u{A}- use the network\n- read /b\\u{202E}c"
  end

  test "a request that names no access grants none" do
    for asked <- [
          nil,
          %{},
          %{"network" => nil, "fileSystem" => nil},
          %{"network" => %{"enabled" => false}, "fileSystem" => %{}},
          %{"network" => %{}, "fileSystem" => %{"entries" => [], "read" => ["/a"]}}
        ] do
      assert Permissions.read(asked) == %{
               kind: "permission",
               text: "Approving allows nothing: Codex named no access it wants.",
               grant: %{}
             }
    end
  end

  test "an answer grants for the turn, or grants nothing" do
    grant = %{"network" => %{"enabled" => true}}

    for decision <- ~w(accept acceptForSession acceptAlways),
        do: assert(Permissions.answer(grant, decision) == %{@nothing | "permissions" => grant})

    for decision <- ~w(decline cancel somethingElse),
        do: assert(Permissions.answer(grant, decision) == @nothing)

    assert Enum.map(Permissions.options(), & &1["decision"]) == ~w(cancel decline accept)
  end

  defp read_files(files), do: Permissions.read(%{"fileSystem" => files})
  defp entry(access, path), do: %{"access" => access, "path" => path}
  defp special(value), do: %{"type" => "special", "value" => value}
end

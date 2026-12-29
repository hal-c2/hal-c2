defmodule HalC2.KeybindingsTest do
  use ExUnit.Case, async: false

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    previous = Application.get_env(:hal_c2, :home)
    Application.put_env(:hal_c2, :home, dir)
    # The files are checked when a test says so (`check/0`), never by a timer.
    Application.put_env(:hal_c2, :settings_check_ms, nil)

    on_exit(fn ->
      Application.put_env(:hal_c2, :home, previous)
      Application.delete_env(:hal_c2, :settings_check_ms)
    end)

    # Edits are made by the settings server, in turn with a member's rules.
    start_supervised!(HalC2.Settings)
    %{path: Path.join(dir, "keybindings.json")}
  end

  @toggle %{"key" => "mod+j", "command" => "terminal.toggle"}
  @palette %{"key" => "mod+k", "command" => "commandPalette.toggle"}

  defp check do
    send(HalC2.Settings, :check)
    :sys.get_state(HalC2.Settings)
    :ok
  end

  test "rules are added, replaced, and removed in the user's file", %{path: path} do
    assert HalC2.Keybindings.rules() == []

    {:ok, _} = HalC2.Keybindings.upsert(%{"key" => "mod+j", "command" => "terminal.toggle"})

    {:ok, %{"rules" => rules}} =
      HalC2.Keybindings.upsert(%{
        "key" => "mod+shift+j",
        "command" => "terminal.toggle",
        "replace" => %{"key" => "mod+j", "command" => "terminal.toggle"}
      })

    assert rules == [%{"key" => "mod+shift+j", "command" => "terminal.toggle"}]
    assert JSON.decode!(File.read!(path)) == rules
    assert Bitwise.band(File.stat!(path).mode, 0o777) == 0o600

    {:ok, %{"rules" => []}} =
      HalC2.Keybindings.remove(%{"key" => "mod+shift+j", "command" => "terminal.toggle"})
  end

  test "a change that leaves the rules as they are is answered, and nobody is told" do
    {:ok, _} = HalC2.Keybindings.upsert(@toggle)
    :ok = HalC2.Settings.watch(self())

    assert {:ok, %{"rules" => [@toggle]}} = HalC2.Keybindings.remove(@palette)
    assert {:ok, %{"rules" => [@toggle]}} = HalC2.Keybindings.upsert(@toggle)
    refute_received {:hal_c2_keybindings, _, _}

    assert {:ok, %{"rules" => []}} = HalC2.Keybindings.remove(@toggle)
    assert_received {:hal_c2_keybindings, _, []}
  end

  test "a file saved with a byte-order mark keeps its rules through an edit", %{path: path} do
    File.write!(path, "\uFEFF" <> ~s([{"key": "mod+j", "command": "terminal.toggle"}]))
    check()
    assert [%{"key" => "mod+j"}] = HalC2.Keybindings.rules()

    {:ok, %{"rules" => rules}} =
      HalC2.Keybindings.upsert(%{"key" => "mod+k", "command" => "commandPalette.toggle"})

    assert ["mod+j", "mod+k"] = rules |> Enum.map(& &1["key"]) |> Enum.sort()
    # Written without the mark, as settings.json is.
    assert "[" <> _ = File.read!(path)
  end

  # keybindings.json kept in a dotfiles repository and linked into place stays a link:
  # an edit writes where the link leads, as a save of settings.json does.
  test "a linked rules file stays a link through an upsert and a remove", %{
    tmp_dir: dir,
    path: path
  } do
    target = Path.join([dir, "dotfiles", "keybindings.json"])
    File.mkdir_p!(Path.dirname(target))
    File.write!(target, "[]")
    File.ln_s!(target, path)
    rule = %{"key" => "mod+j", "command" => "terminal.toggle"}

    assert {:ok, %{"rules" => [^rule]}} = HalC2.Keybindings.upsert(rule)
    assert {:ok, %{type: :symlink}} = File.lstat(path)
    assert JSON.decode!(File.read!(target)) == [rule]
    assert Bitwise.band(File.stat!(target).mode, 0o777) == 0o600

    assert {:ok, %{"rules" => []}} = HalC2.Keybindings.remove(rule)
    assert {:ok, %{type: :symlink}} = File.lstat(path)
    assert JSON.decode!(File.read!(target)) == []
    refute File.exists?(target <> ".hal-c2.tmp")
    refute File.exists?(path <> ".hal-c2.tmp")
  end

  test "a rules file that cannot be written fails the edit, and the settings server stays up",
       %{path: path} do
    {_, version} = HalC2.Settings.get()
    server = Process.whereis(HalC2.Settings)
    :ok = HalC2.Settings.watch(self())
    # The rules are written to `<path>.hal-c2.tmp` first; a directory there refuses them.
    File.mkdir_p!(path <> ".hal-c2.tmp")

    assert {:error, message} =
             HalC2.Keybindings.upsert(%{"key" => "mod+j", "command" => "terminal.toggle"})

    assert message =~ "keybindings.json.hal-c2.tmp"
    assert Process.whereis(HalC2.Settings) == server
    assert {_, ^version} = HalC2.Settings.get()
    assert HalC2.Keybindings.rules() == []
    refute_received {:hal_c2_keybindings, _, _}

    File.rmdir!(path <> ".hal-c2.tmp")
    rule = %{"key" => "mod+j", "command" => "terminal.toggle"}
    assert {:ok, %{"rules" => [^rule]}} = HalC2.Keybindings.upsert(rule)
    # The watch survived the failed edit.
    assert_received {:hal_c2_keybindings, _, [^rule]}
  end

  test "an edit whose record cannot be saved stands and is stamped, and the next one saves it",
       %{path: path} do
    rule = %{"key" => "mod+j", "command" => "terminal.toggle"}
    other = %{"key" => "mod+k", "command" => "commandPalette.toggle"}
    server = Process.whereis(HalC2.Settings)
    # The records are written to `settings-shared.json.hal-c2.tmp` first.
    tmp = Path.join(HalC2.Paths.config_dir(), "settings-shared.json.hal-c2.tmp")
    File.mkdir_p!(tmp)

    ExUnit.CaptureLog.capture_log(fn ->
      assert {:ok, %{"rules" => [^rule]}} = HalC2.Keybindings.upsert(rule)
    end)

    assert JSON.decode!(File.read!(path)) == [rule]
    assert Process.whereis(HalC2.Settings) == server
    assert %{"keybindings" => %{"value" => [^rule]}} = HalC2.Settings.shared_records()
    refute File.exists?(Path.join(HalC2.Paths.config_dir(), "settings-shared.json"))

    File.rmdir!(tmp)
    {:ok, _} = HalC2.Keybindings.upsert(other)
    assert %{"keybindings" => %{"value" => [^rule, ^other]}} = HalC2.Settings.shared_records()

    assert %{"keybindings" => %{"value" => [^rule, ^other]}} =
             JSON.decode!(File.read!(Path.join(HalC2.Paths.config_dir(), "settings-shared.json")))
  end

  test "entries that are not rules are skipped", %{path: path} do
    File.write!(path, ~s([{"key": "mod+k", "command": "commandPalette.toggle"}, 3, {"key": 1}]))
    check()

    assert HalC2.Keybindings.rules() == [
             %{"key" => "mod+k", "command" => "commandPalette.toggle"}
           ]
  end

  test "a file that starts with a byte order mark is read like any other", %{path: path} do
    File.write!(path, ["\uFEFF", JSON.encode!([@toggle])])
    check()

    assert HalC2.Keybindings.config() == %{rules: [@toggle], issues: []}
    assert {:ok, %{"rules" => [@toggle, @palette]}} = HalC2.Keybindings.upsert(@palette)
    assert JSON.decode!(File.read!(path)) == [@toggle, @palette]
  end

  test "a byte in the message is the byte in the file, a byte order mark counted", %{path: path} do
    for {mark, byte} <- [{"", 3}, {"\uFEFF", 6}] do
      text = mark <> "[1,]"
      File.write!(path, text)
      assert binary_part(text, byte, 1) == "]"
      assert {:error, message} = HalC2.Keybindings.upsert(@toggle)
      assert message =~ "the JSON is invalid at byte #{byte}."
    end
  end

  test "what cannot be used is told by its place in the file", %{path: path} do
    File.write!(
      path,
      JSON.encode!([@toggle, %{"key" => "mod+k"}, "mod+k", Map.put(@palette, "when", 7)])
    )

    check()

    assert %{rules: [@toggle], issues: issues} = HalC2.Keybindings.config()

    assert issues == [
             %{
               "kind" => "keybindings.invalid-entry",
               "index" => 1,
               "message" => "Entry 2 of keybindings.json is ignored: the command is missing"
             },
             %{
               "kind" => "keybindings.invalid-entry",
               "index" => 2,
               "message" => "Entry 3 of keybindings.json is ignored: it is not a rule"
             },
             %{
               "kind" => "keybindings.invalid-entry",
               "index" => 3,
               "message" =>
                 "Entry 4 of keybindings.json is ignored: the condition must be 1 to 256 characters"
             }
           ]
  end

  # What the user wrote is lost once a change is saved over a file the MC could not read.
  describe "a file that cannot be used" do
    for {name, text, reason} <- [
          {"an object", ~s({"key": "mod+j", "command": "terminal.toggle"}),
           "not a list of rules"},
          {"a number", "7", "not a list of rules"},
          {"a list cut short", ~s([{"key": "mod+j", "command": ), "the JSON ends too early"},
          {"a trailing comma", ~s([{"key": "mod+j", "command": "x"},]), "invalid at byte"},
          {"UTF-16", :unicode.characters_to_binary("[]", :utf8, {:utf16, :little}),
           "invalid at byte"}
        ] do
      @text text
      @reason reason

      test "(#{name}) is not changed by a client, and is said to be malformed", %{path: path} do
        File.write!(path, @text)
        :ok = HalC2.Settings.watch(self())

        for change <- [&HalC2.Keybindings.upsert/1, &HalC2.Keybindings.remove/1] do
          assert {:error, message} = change.(@toggle)
          assert message =~ "keybindings.json is malformed"
          assert message =~ @reason
          assert message =~ "Fix or remove it"
          assert File.read!(path) == @text
        end

        ExUnit.CaptureLog.capture_log(fn -> for _ <- 1..2, do: check() end)
        assert %{rules: [], issues: [issue]} = HalC2.Keybindings.config()
        assert %{"kind" => "keybindings.malformed-config", "message" => message} = issue
        assert message =~ @reason
        refute_received {:hal_c2_keybindings, _, _}
      end
    end

    test "(it cannot be read at all) is not taken for one with no rules", %{path: path} do
      # A directory answers a read with an error that is not a missing file's.
      File.mkdir_p!(path)

      for change <- [&HalC2.Keybindings.upsert/1, &HalC2.Keybindings.remove/1] do
        assert {:error, message} = change.(@toggle)
        assert message =~ "keybindings.json cannot be read"
      end

      ExUnit.CaptureLog.capture_log(fn -> for _ <- 1..2, do: check() end)

      assert %{issues: [%{"kind" => "keybindings.malformed-config"}]} =
               HalC2.Keybindings.config()

      assert File.dir?(path)
    end

    test "takes changes again once it is repaired", %{path: path} do
      File.write!(path, "[")
      assert {:error, _} = HalC2.Keybindings.upsert(@toggle)
      File.write!(path, JSON.encode!([@palette]))
      assert {:ok, %{"rules" => [@palette, @toggle]}} = HalC2.Keybindings.upsert(@toggle)
    end
  end

  test "an empty file is one with no rules", %{path: path} do
    for text <- ["", " \n", "\uFEFF"] do
      File.write!(path, text)
      for _ <- 1..2, do: check()
      assert HalC2.Keybindings.config() == %{rules: [], issues: []}
      assert {:ok, %{"rules" => [@toggle]}} = HalC2.Keybindings.upsert(@toggle)
      assert JSON.decode!(File.read!(path)) == [@toggle]
    end
  end

  describe "what else the user wrote in the list" do
    @note "// terminals"
    @half %{"key" => "mod+x"}

    test "stays where it is through a change", %{path: path} do
      commented = Map.put(@toggle, "comment", "mine")
      File.write!(path, JSON.encode!([@note, commented, @half, @palette]))
      other = %{"key" => "mod+p", "command" => "diff.toggle"}

      assert {:ok, %{"rules" => [@toggle, @palette, ^other]}} = HalC2.Keybindings.upsert(other)
      assert JSON.decode!(File.read!(path)) == [@note, commented, @half, @palette, other]

      assert {:ok, %{"rules" => [@toggle, ^other]}} = HalC2.Keybindings.remove(@palette)
      assert JSON.decode!(File.read!(path)) == [@note, commented, @half, other]
    end

    test "stays with a rule that is replaced", %{path: path} do
      File.write!(path, JSON.encode!([Map.put(@toggle, "comment", "mine"), @note]))
      moved = %{@toggle | "key" => "mod+shift+j"}

      assert {:ok, %{"rules" => [^moved]}} =
               HalC2.Keybindings.upsert(Map.put(moved, "replace", @toggle))

      assert JSON.decode!(File.read!(path)) == [@note, Map.put(moved, "comment", "mine")]
    end

    test "does not count towards the most rules kept", %{path: path} do
      rules = for i <- 1..256, do: %{"key" => "mod+#{i}", "command" => "x"}
      File.write!(path, JSON.encode!([@note | rules] ++ [@half]))

      assert {:ok, %{"rules" => kept}} = HalC2.Keybindings.upsert(@toggle)
      assert kept == tl(rules) ++ [@toggle]
      assert JSON.decode!(File.read!(path)) == [@note | tl(rules)] ++ [@half, @toggle]
    end

    test "stays when a member's rules are placed in the file" do
      place = &HalC2.Keybindings.place/2
      commented = Map.put(@toggle, "comment", "mine")
      entries = [@note, commented, @half, @palette]
      other = %{"key" => "mod+p", "command" => "diff.toggle"}

      assert place.(entries, [@toggle, @palette]) == entries
      assert place.(entries, [@toggle]) == [@note, commented, @half]
      assert place.(entries, [other]) == [@note, @half, other]
      assert place.(entries, []) == [@note, @half]
      assert place.([], [other, @toggle]) == [other, @toggle]

      # In the member's order, whatever the file's was.
      for rules <- [[@palette, @toggle], [@toggle, other, @palette], [@toggle, @toggle]] do
        placed = place.(entries, rules)
        assert HalC2.Keybindings.rules(placed) == rules
        assert commented in placed and @note in placed and @half in placed
      end
    end
  end

  # The file is the user's: an edit writes only the rule it is about.
  describe "a file laid out by hand" do
    @laid_out """
    [
      { "key" : "mod+shift+9", "command": "hologram.open", "size": 1.0 },

      {"key": "mod+j",  "command": "terminal.toggle"},
      {"key":"mod+k","command":"commandPalette.toggle"}
    ]
    """

    setup %{path: path} do
      File.write!(path, @laid_out)
      check()
    end

    test "keeps every other byte through a change", %{path: path} do
      other = %{"key" => "mod+p", "command" => "diff.toggle"}
      added = JSON.encode!(other)

      assert {:ok, _} = HalC2.Keybindings.upsert(other)

      assert File.read!(path) ==
               String.replace(@laid_out, "toggle\"}\n]", "toggle\"},\n  #{added}\n]")

      assert {:ok, _} = HalC2.Keybindings.remove(other)
      assert File.read!(path) == @laid_out

      # The one in the middle goes with the space before it.
      assert {:ok, _} = HalC2.Keybindings.remove(@toggle)

      assert File.read!(path) ==
               String.replace(
                 @laid_out,
                 ~s(\n\n  {"key": "mod+j",  "command": "terminal.toggle"},),
                 ""
               )
    end

    test "is left as it is by a change that changes nothing", %{path: path} do
      assert {:ok, _} = HalC2.Keybindings.remove(%{@toggle | "key" => "mod+x"})
      assert File.read!(path) == @laid_out
      assert {:ok, _} = HalC2.Keybindings.upsert(@palette)
      assert File.read!(path) == @laid_out
    end

    test "keeps a rule's own text where a change moves it last", %{path: path} do
      assert {:ok, %{"rules" => rules}} = HalC2.Keybindings.upsert(@toggle)
      assert List.last(rules) == @toggle
      assert File.read!(path) =~ ~s(,\n  {"key": "mod+j",  "command": "terminal.toggle"}\n])
    end

    test "keeps its own text where a member's rules are placed in it", %{path: path} do
      seen = File.read(path)
      {:ok, entries} = HalC2.Keybindings.parse(seen)
      unknown = %{"key" => "mod+shift+9", "command" => "hologram.open"}

      assert HalC2.Keybindings.written(
               seen,
               HalC2.Keybindings.place(entries, [unknown, @toggle, @palette])
             ) == @laid_out

      assert HalC2.Keybindings.written(seen, HalC2.Keybindings.place(entries, [])) == "[\n]\n"

      # A member's rule ahead of the file's first, which then stands behind a comma.
      seen = {:ok, ~s([{"key":"mod+j", "command":"terminal.toggle"}])}
      {:ok, entries} = HalC2.Keybindings.parse(seen)
      rules = [@palette, @toggle]
      text = HalC2.Keybindings.written(seen, HalC2.Keybindings.place(entries, rules))
      assert JSON.decode!(text) == rules
      assert text =~ ~s({"key":"mod+j", "command":"terminal.toggle"})
    end
  end

  # A client names a rule as its page shows it, which need not be how the file has it.
  describe "a rule spelled another way" do
    for {written, named} <- [
          {%{"key" => "Shift+Cmd+R"}, %{"key" => "meta+shift+r"}},
          {%{"key" => "Control + Option + Esc"}, %{"key" => "alt+ctrl+escape"}},
          {%{"key" => "mod+Space"}, %{"key" => "Mod+space"}},
          {%{"key" => "MOD++"}, %{"key" => "mod++"}},
          {%{"key" => "a", "when" => "terminalFocus&&!previewFocus"},
           %{"key" => "a", "when" => "terminalFocus && !(previewFocus)"}},
          {%{"key" => "a", "when" => "a||b && c"}, %{"key" => "a", "when" => "a || (b&&c)"}}
        ] do
      @written Map.put(written, "command", "chat.new")
      @named Map.put(named, "command", "chat.new")

      test "(#{inspect(written)}) is the one removed and replaced", %{path: path} do
        for change <- [
              fn -> HalC2.Keybindings.remove(@named) end,
              fn -> HalC2.Keybindings.upsert(Map.put(@toggle, "replace", @named)) end,
              fn -> HalC2.Keybindings.upsert(@named) end
            ] do
          File.write!(path, JSON.encode!([@written, @palette]))
          assert {:ok, %{"rules" => rules}} = change.()
          refute @written in rules
          assert @palette in rules
        end
      end
    end

    for {written, named} <- [
          {%{"key" => "mod+r"}, %{"key" => "ctrl+r"}},
          {%{"key" => "shift+r"}, %{"key" => "r"}},
          {%{"key" => "a+b"}, %{"key" => "b+a"}},
          {%{"key" => "a", "when" => "x"}, %{"key" => "a"}},
          {%{"key" => "a", "when" => "X"}, %{"key" => "a", "when" => "x"}},
          {%{"key" => "a", "when" => "(x||y)&&z"}, %{"key" => "a", "when" => "x||y&&z"}},
          {%{"key" => "a", "when" => "x &&"}, %{"key" => "a", "when" => "x&&"}}
        ] do
      @written Map.put(written, "command", "chat.new")
      @named Map.put(named, "command", "chat.new")

      test "(#{inspect(written)}) is not taken for #{inspect(named)}", %{path: path} do
        File.write!(path, JSON.encode!([@written]))
        assert {:ok, %{"rules" => [@written]}} = HalC2.Keybindings.remove(@named)
      end
    end
  end

  describe "the file edited by hand" do
    setup do
      :ok = HalC2.Settings.watch(self())
    end

    test "reaches watchers once and is stamped as this MC's change", %{path: path} do
      File.write!(path, JSON.encode!([@note, @toggle]))
      check()
      assert_received {:hal_c2_keybindings, _, [@toggle]}
      id = HalC2.Environment.id()
      shared = HalC2.Settings.shared_records()
      assert %{"keybindings" => %{"by" => ^id, "value" => [@toggle]}} = shared
      assert JSON.decode!(File.read!(path)) == [@note, @toggle]

      check()
      refute_received {:hal_c2_keybindings, _, _}
      assert HalC2.Settings.shared_records() == shared
    end

    test "says nothing where the rules are the same", %{path: path} do
      {:ok, _} = HalC2.Keybindings.upsert(@toggle)
      assert_received {:hal_c2_keybindings, _, [@toggle]}
      shared = HalC2.Settings.shared_records()

      for text <- [
            JSON.encode!([@toggle]),
            "[\n  " <> JSON.encode!(@toggle) <> "\n]\n",
            JSON.encode!([@note, Map.put(@toggle, "comment", "mine")])
          ] do
        File.write!(path, text)
        check()
        refute_received {:hal_c2_keybindings, _, _}
        assert HalC2.Settings.shared_records() == shared
        assert File.read!(path) == text
      end
    end

    # Half a list is no JSON, so a check can find an editor's save half done.
    test "means no rules once two checks find it cannot be used, until it is repaired", %{
      path: path
    } do
      {:ok, _} = HalC2.Keybindings.upsert(@toggle)
      assert_received {:hal_c2_keybindings, _, [@toggle]}
      shared = HalC2.Settings.shared_records()

      ExUnit.CaptureLog.capture_log(fn ->
        File.write!(path, "[{")
        check()
        refute_received {:hal_c2_keybindings, _, _}
        assert HalC2.Keybindings.config() == %{rules: [@toggle], issues: []}

        # Still being written, so not what the last check found.
        File.write!(path, ~s([{"key"))
        check()
        assert_received {:hal_c2_keybindings, _, []}
        assert %{rules: [], issues: [issue]} = HalC2.Keybindings.config()
        assert issue["kind"] == "keybindings.malformed-config"

        check()
        refute_received {:hal_c2_keybindings, _, _}
      end)

      # The members keep the rules this MC last read, and are told nothing.
      assert HalC2.Settings.shared_records() == shared

      # Back to what it held before.
      File.write!(path, JSON.encode!([@toggle]))
      check()
      assert_received {:hal_c2_keybindings, _, [@toggle]}
      assert HalC2.Keybindings.config() == %{rules: [@toggle], issues: []}
      assert HalC2.Settings.shared_records() == shared
    end

    for {name, text} <- [{"emptied", ""}, {"removed", nil}, {"half written", "[{"}] do
      @text text

      test "gives a client connecting while it is #{name} the rules the others have", %{
        path: path
      } do
        {:ok, _} = HalC2.Keybindings.upsert(@toggle)
        assert_received {:hal_c2_keybindings, _, [@toggle]}

        # The same content is back before anyone could be told it had gone, so a client
        # that connects now is told nothing more.
        if @text, do: File.write!(path, @text), else: File.rm!(path)
        assert HalC2.Keybindings.config() == %{rules: [@toggle], issues: []}
        check()
        assert HalC2.Keybindings.config() == %{rules: [@toggle], issues: []}
        File.write!(path, JSON.encode!([@toggle]))
        check()
        refute_received {:hal_c2_keybindings, _, _}
      end
    end

    # An MC from before the server held the rules had told its clients what the record says.
    test "goes by the rules clients were told once the MC is updated in place", %{path: path} do
      {:ok, _} = HalC2.Keybindings.upsert(@toggle)
      assert_received {:hal_c2_keybindings, _, [@toggle]}
      File.write!(path, JSON.encode!([@palette]))

      :ok = :sys.suspend(HalC2.Settings)

      :sys.replace_state(HalC2.Settings, fn state ->
        :ets.delete(HalC2.Settings, :keybindings)
        Map.delete(state, :keybindings)
      end)

      :ok = :sys.change_code(HalC2.Settings, HalC2.Settings, nil, [])
      :ok = :sys.resume(HalC2.Settings)

      assert HalC2.Keybindings.config() == %{rules: [@toggle], issues: []}
      check()
      assert_received {:hal_c2_keybindings, _, [@palette]}
      assert HalC2.Keybindings.config() == %{rules: [@palette], issues: []}
    end

    test "is what a client connecting is given once those connected were told", %{path: path} do
      File.write!(path, JSON.encode!([@toggle]))
      assert HalC2.Keybindings.rules() == []
      check()
      assert_received {:hal_c2_keybindings, _, [@toggle]}
      assert HalC2.Keybindings.rules() == [@toggle]
    end

    # An editor can empty or remove the file before it writes the new one.
    for {name, empty} <- [{"emptied", :write}, {"removed", :rm}] do
      @empty empty

      test "means no rules only when it is still #{name} at the next check", %{path: path} do
        {:ok, _} = HalC2.Keybindings.upsert(@toggle)
        assert_received {:hal_c2_keybindings, _, [@toggle]}
        shared = HalC2.Settings.shared_records()
        empty = fn -> if @empty == :rm, do: File.rm!(path), else: File.write!(path, "") end

        empty.()
        check()
        refute_received {:hal_c2_keybindings, _, _}
        assert HalC2.Settings.shared_records() == shared

        File.write!(path, JSON.encode!([@toggle, @palette]))
        check()
        assert_received {:hal_c2_keybindings, _, [@toggle, @palette]}

        empty.()
        check()
        refute_received {:hal_c2_keybindings, _, _}
        check()
        assert_received {:hal_c2_keybindings, _, []}
        records = HalC2.Settings.shared_records()

        # Emptied is a change to share; a file that is gone is a machine starting over,
        # as with settings.json, which learns the rules from the members again.
        if @empty == :rm,
          do: assert(records == %{}),
          else: refute(Map.has_key?(records["keybindings"], "value"))
      end
    end
  end

  # A program holding the file makes the rename fail on Windows: the save waits it out
  # for a bounded number of tries, then gives up and leaves the file as it was.
  describe "on Windows, a program holding the file" do
    setup do
      put_env(:os_type, {:win32, :nt})
      put_env(:hold_wait_ms, 0)
      :ok
    end

    defp put_env(key, value) do
      previous = Application.fetch_env(:hal_c2, key)
      Application.put_env(:hal_c2, key, value)

      on_exit(fn ->
        case previous do
          {:ok, old} -> Application.put_env(:hal_c2, key, old)
          :error -> Application.delete_env(:hal_c2, key)
        end
      end)
    end

    defp hold(count) do
      holds = :counters.new(1, [])
      :counters.put(holds, 1, count)

      put_env(:file_rename, fn tmp, path ->
        :counters.add(holds, 1, -1)
        if :counters.get(holds, 1) >= 0, do: {:error, :ebusy}, else: File.rename(tmp, path)
      end)
    end

    @rule %{"key" => "mod+j", "command" => "terminal.toggle"}

    test "the save is made once it lets go", %{path: path} do
      hold(20)
      assert {:ok, %{"rules" => [@rule]}} = HalC2.Keybindings.upsert(@rule)
      assert JSON.decode!(File.read!(path)) == [@rule]
    end

    test "the save gives up after about two seconds and leaves no file behind", %{path: path} do
      hold(21)
      assert {:error, _} = HalC2.Settings.edit_keybindings(&(&1 ++ [@rule]))
      refute File.exists?(path)
      assert File.ls!(Path.dirname(path)) |> Enum.filter(&(&1 =~ "keybindings")) == []
    end

    test "a file saved by someone else meanwhile is kept", %{path: path} do
      theirs = %{"key" => "mod+k", "command" => "commandPalette.toggle"}

      put_env(:file_rename, fn _tmp, _path ->
        File.write!(path, JSON.encode!([theirs]))
        {:error, :eacces}
      end)

      assert {:error, message} = HalC2.Settings.edit_keybindings(&(&1 ++ [@rule]))
      assert message =~ "changed meanwhile"
      assert JSON.decode!(File.read!(path)) == [theirs]
    end

    test "a holder that blocks reads too is waited out, not taken for a change", %{path: path} do
      File.write!(path, "[]")
      on_exit(fn -> File.chmod(path, 0o600) end)

      put_env(:file_rename, fn _tmp, path ->
        File.chmod!(path, 0o000)
        {:error, :eacces}
      end)

      assert {:error, message} = HalC2.Settings.edit_keybindings(&(&1 ++ [@rule]))
      refute message =~ "changed meanwhile"
      assert message =~ "permission denied"
      File.chmod!(path, 0o600)
      assert File.read!(path) == "[]"
    end
  end

  test "on any other system a held file fails the save at once", %{path: path} do
    tries = :counters.new(1, [])
    previous = Application.fetch_env(:hal_c2, :file_rename)

    Application.put_env(:hal_c2, :file_rename, fn _tmp, _path ->
      :counters.add(tries, 1, 1)
      {:error, :eacces}
    end)

    on_exit(fn ->
      case previous do
        {:ok, old} -> Application.put_env(:hal_c2, :file_rename, old)
        :error -> Application.delete_env(:hal_c2, :file_rename)
      end
    end)

    assert {:error, _} =
             HalC2.Settings.edit_keybindings(&(&1 ++ [%{"key" => "a", "command" => "b"}]))

    assert :counters.get(tries, 1) == 1
    refute File.exists?(path)
  end
end

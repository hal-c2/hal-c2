defmodule HalC2.ProviderInstanceIdsTest do
  use ExUnit.Case, async: false

  alias HalC2.ProviderInstanceIds, as: Ids
  alias HalC2.Settings

  @moduletag :tmp_dir

  # The cases mirror the desktop's tests of `slug` and `derive_id` in
  # apps/desktop/shell/src/provider/drivers.rs: a client and the MC name an instance alike.
  test "a label becomes an id suffix" do
    assert Ids.slug("  Work Account! ") == "work_account"
    assert Ids.slug("--a--b--") == "a_b"
    assert Ids.slug("日本") == ""
    assert Ids.slug(String.duplicate("x", 60)) == String.duplicate("x", 48)
  end

  test "an id derives from the driver and label, numbered past the taken ones" do
    none = MapSet.new()
    assert Ids.derive("codex", "", none) == "codex"
    assert Ids.derive("codex", "Codex", none) == "codex"
    assert Ids.derive("acpRegistry", "", none) == "acpRegistry_custom"
    assert Ids.derive("claudeAgent", "Work", none) == "claudeAgent_work"
    assert Ids.derive("codex", "日本", none) == ""

    taken = MapSet.new(["codex", "codex_work", "codex_work_2"])
    assert Ids.derive("codex", "Work", MapSet.new(["codex_work"])) == "codex_work_2"
    assert Ids.derive("codex", "Work", taken) == "codex_work_3"
    assert Ids.derive("codex", "", taken) == "codex_2"

    long = "codex_" <> String.duplicate("x", 48)
    numbered = Ids.derive("codex", String.duplicate("x", 60), MapSet.new([long]))
    assert numbered == String.slice(long, 0, 62) <> "_2"
    assert String.length(numbered) <= 64
  end

  test "an id that cannot name an instance says why" do
    assert Ids.invalid("") == "Instance ID is required."

    assert Ids.invalid("9lives") ==
             "Instance ID must start with a letter and use only letters, digits, '-', or '_'."

    assert Ids.invalid(String.duplicate("a", 65)) ==
             "Instance ID must be 64 characters or fewer."

    assert Ids.invalid("codex", MapSet.new(["codex"])) ==
             "An instance named 'codex' already exists."

    assert Ids.invalid("codex-work_2") == nil
  end

  test "an id with a trailing newline is refused, as the desktop refuses it" do
    for id <- ["codex_work\n", "codex\nwork", "\ncodex"] do
      assert Ids.invalid(id) ==
               "Instance ID must start with a letter and use only letters, digits, '-', or '_'.",
             inspect(id)
    end
  end

  describe "with settings" do
    setup %{tmp_dir: dir} do
      Application.put_env(:hal_c2, :home, dir)
      start_supervised!(Settings)
      :ok
    end

    test "an add derives the id, writes the instance and numbers the next one" do
      input = %{"driver" => "claudeAgent", "label" => " Work ", "accentColor" => ""}

      assert {:ok, %{"instanceId" => "claudeAgent_work", "version" => first}} =
               Ids.add(input, fn -> [] end)

      assert {:ok, %{"instanceId" => "claudeAgent_work_2", "version" => version}} =
               Ids.add(input, fn -> [] end)

      assert version == first + 1
      assert {%{"providerInstances" => instances}, ^version} = Settings.get()

      assert instances["claudeAgent_work"] == %{
               "driver" => "claudeAgent",
               "enabled" => true,
               "displayName" => "Work"
             }
    end

    test "an accent is kept as a lower-case #rrggbb, and anything else is dropped" do
      add = fn label, accent ->
        Ids.add(%{"driver" => "codex", "label" => label, "accentColor" => accent}, fn -> [] end)
      end

      assert {:ok, %{"instanceId" => "codex_one"}} = add.("One", " #A1B2C3 ")
      assert {:ok, %{"instanceId" => "codex_two"}} = add.("Two", "red")
      assert {:ok, %{"instanceId" => "codex_three"}} = add.("Three", "#abc")

      assert {%{"providerInstances" => instances}, _version} = Settings.get()
      assert instances["codex_one"]["accentColor"] == "#a1b2c3"
      refute Map.has_key?(instances["codex_two"], "accentColor")
      refute Map.has_key?(instances["codex_three"], "accentColor")
    end

    test "a listed provider's id is taken" do
      assert {:error, %{"_tag" => "ProviderInstanceIdError", "instanceId" => "cursor"} = error} =
               Ids.add(%{"driver" => "cursor", "instanceId" => "cursor"}, fn -> ["cursor"] end)

      assert error["message"] == "An instance named 'cursor' already exists."
      assert Settings.settings() == %{}
    end

    test "an add without a driver is refused" do
      assert {:error, %{"_tag" => "ProviderInstanceIdError"}} =
               Ids.add(%{"label" => "Work"}, fn -> [] end)
    end

    # A client that writes the whole document cannot add an id the rules refuse, but an
    # instance already held under one (written before the rules) is kept.
    test "a settings write refuses a new malformed instance id" do
      held = %{"providerInstances" => %{"1held" => %{"driver" => "codex"}}}
      assert {:ok, version} = Settings.put(held, elem(Settings.get(), 1))

      bad = put_in(held, ["providerInstances", "9lives"], %{"driver" => "codex"})

      assert {:error, %{"providerInstanceId" => "9lives", "message" => message}} =
               HalC2.Rpc.handle("hal-c2.writeSettings", %{"settings" => bad, "version" => version})

      assert message =~ "must start with a letter"

      kept = put_in(held, ["providerInstances", "1held", "enabled"], false)

      assert {:ok, %{"version" => _}} =
               HalC2.Rpc.handle("hal-c2.writeSettings", %{
                 "settings" => kept,
                 "version" => version
               })
    end
  end
end

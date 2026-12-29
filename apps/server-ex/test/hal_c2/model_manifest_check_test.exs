defmodule HalC2.ModelManifestCheckTest do
  @moduledoc """
  When the model manifest is fetched, and which provider updates bring a model. The model
  of the first, over any order of events, is `prop/hal_c2/model_manifest_prop_test.exs`.
  """
  use ExUnit.Case, async: false

  alias HalC2.Environment
  alias HalC2.ModelManifest

  @moduletag :tmp_dir
  @now 1_800_000_000_000
  @env [
    :home,
    :model_manifest_url,
    :model_manifest_bundled,
    :model_manifest_now_ms,
    :codex_command,
    :claude_command
  ]

  setup %{tmp_dir: dir} do
    prior = for key <- @env, do: {key, Application.fetch_env(:hal_c2, key)}
    url = Path.join(dir, "published.json")

    for {key, value} <- [
          home: dir,
          model_manifest_url: url,
          model_manifest_bundled: manifest("2030-01-01", "bundled"),
          model_manifest_now_ms: @now,
          codex_command: ["hal-c2-test-no-codex"],
          claude_command: ["hal-c2-test-no-claude"]
        ],
        do: Application.put_env(:hal_c2, key, value)

    ModelManifest.forget()

    on_exit(fn ->
      ModelManifest.forget()
      # A manifest that reaches the clients has Codex checked, and here there is none.
      HalC2.Codex.Provider.record_check("codex", nil)

      for {key, value} <- prior do
        case value do
          {:ok, value} -> Application.put_env(:hal_c2, key, value)
          :error -> Application.delete_env(:hal_c2, key)
        end
      end
    end)

    start_supervised!(HalC2.Settings)
    %{url: url}
  end

  defp manifest(day, model) do
    %{
      "version" => 1,
      "updatedAt" => day <> "T00:00:00Z",
      "currentModels" => %{"codex" => [model]}
    }
  end

  defp publish(url, day, model), do: File.write!(url, JSON.encode!(manifest(day, model)))
  defp used, do: ModelManifest.current()["currentModels"]["codex"]
  defp check, do: ModelManifest.check(fn -> :ok end)
  defp clock(ms), do: Application.put_env(:hal_c2, :model_manifest_now_ms, @now + ms)

  test "a check fetches again only five minutes after the last try, found or not", %{url: url} do
    assert check() == :unchanged

    publish(url, "2030-01-02", "new")
    clock(299_999)
    assert check() == :unchanged
    assert used() == ["bundled"]

    clock(300_000)
    assert check() == :changed
    assert used() == ["new"]
  end

  test "a refresh by hand does not wait, and counts as a try", %{url: url} do
    assert check() == :unchanged
    publish(url, "2030-01-02", "new")
    assert ModelManifest.refresh()["currentModels"]["codex"] == ["new"]

    publish(url, "2030-01-03", "newer")
    assert check() == :unchanged
    assert used() == ["new"]
  end

  test "an older manifest than the one in use does not replace it", %{url: url} do
    publish(url, "2030-01-03", "newer")
    assert check() == :changed

    publish(url, "2030-01-02", "stale copy")
    clock(300_000)
    assert check() == :unchanged
    assert used() == ["newer"]
    ModelManifest.forget()
    assert used() == ["newer"]
  end

  test "what is to come before a change comes before it, and only with one", %{url: url} do
    test = self()
    before = fn -> send(test, {:before, used()}) end
    publish(url, "2030-01-02", "new")

    assert ModelManifest.check(before) == :changed
    assert_received {:before, ["bundled"]}

    clock(300_000)
    assert ModelManifest.check(before) == :unchanged
    refute_received {:before, _}
  end

  test "an MC that runs fetches at most once an hour, over a restart too", %{url: url} do
    publish(url, "2030-01-02", "new")
    assert ModelManifest.keep() == :changed

    publish(url, "2030-01-03", "newer")
    clock(3_599_999)
    assert ModelManifest.keep() == :unchanged
    ModelManifest.forget()
    assert ModelManifest.keep() == :unchanged
    assert used() == ["new"]

    clock(3_600_000)
    assert ModelManifest.keep() == :changed
    assert used() == ["newer"]
  end

  test "one whose download failed tries again after five minutes", %{url: url} do
    assert ModelManifest.keep() == :unchanged

    publish(url, "2030-01-02", "new")
    clock(299_999)
    assert ModelManifest.keep() == :unchanged
    assert used() == ["bundled"]

    clock(300_000)
    assert ModelManifest.keep() == :changed
  end

  test "a release newer than its cached copy fetches at once", %{url: url} do
    publish(url, "2030-01-02", "new")
    assert ModelManifest.keep() == :changed

    Application.put_env(:hal_c2, :model_manifest_bundled, manifest("2030-01-03", "released"))
    publish(url, "2030-01-04", "newest")
    ModelManifest.forget()
    assert ModelManifest.keep() == :changed
    assert used() == ["newest"]
  end

  test "a download older than the release counts over a restart too", %{url: url} do
    publish(url, "2029-12-31", "stale copy")
    assert ModelManifest.keep() == :unchanged

    publish(url, "2030-01-02", "new")
    clock(3_599_999)
    ModelManifest.forget()
    assert ModelManifest.keep() == :unchanged
    assert used() == ["bundled"]

    clock(3_600_000)
    assert ModelManifest.keep() == :changed
  end

  test "readers of a freshly started MC do not undo a fetch they overlap", %{url: url} do
    # Long enough on disk that the readers are still at it when the fetch is done.
    long = Map.put(manifest("2030-01-02", "kept"), "padding", Enum.to_list(1..300_000))
    File.write!(url, JSON.encode!(long))
    assert ModelManifest.refresh() == long
    publish(url, "2030-01-03", "new")
    ModelManifest.forget()

    fetch = Task.async(fn -> ModelManifest.refresh() end)
    readers = for _ <- 1..12, do: Task.async(fn -> ModelManifest.current() end)
    Task.await_many([fetch | readers], HalC2.Test.Wait.ms())
    assert used() == ["new"]
  end

  test "a manifest the MC fetches by itself reaches its clients", %{url: url} do
    :ok = HalC2.Settings.watch(self())
    publish(url, "2030-01-02", "new")
    assert Environment.keep_manifest() == :ok
    assert used() == ["new"]
    assert_receive {:hal_c2_providers_changed, _}, 5_000
  end

  test "a client opening its model picker brings the newer manifest", %{url: url} do
    :ok = HalC2.Settings.watch(self())
    publish(url, "2030-01-02", "new")
    opened = %{"modelCatalogOnly" => true}

    assert {:ok, %{"providers" => []}} = Environment.refresh_providers(opened)
    assert used() == ["new"]
    assert_receive {:hal_c2_providers_changed, _}, 5_000

    publish(url, "2030-01-03", "newer")
    assert {:ok, %{"providers" => []}} = Environment.refresh_providers(opened)
    assert used() == ["new"]

    # Clients ask only an MC that says it knows the question.
    assert %{"modelCatalogRefresh" => true} = Environment.descriptor()["capabilities"]
  end

  test "the current models a CLI is too old for are named with the version they need" do
    model = fn slug, status, min ->
      %{
        "slug" => slug,
        "name" => String.upcase(slug),
        "status" => status,
        "adapter" => %{"codex" => %{"minVersion" => min}}
      }
    end

    models = [
      model.("next", "current", "2.0.0"),
      model.("old", "legacy", "2.0.0"),
      model.("held", "current", "1.5.0"),
      model.("odd", "current", "soon"),
      %{"slug" => "free", "name" => "FREE", "status" => "current"}
    ]

    bundled =
      Map.put(manifest("2030-01-01", "next"), "providers", %{
        "codex" => %{"profiles" => %{}, "models" => models}
      })

    Application.put_env(:hal_c2, :model_manifest_bundled, bundled)
    ModelManifest.forget()
    next = %{"slug" => "next", "name" => "NEXT", "minVersion" => "2.0.0"}

    assert ModelManifest.update_required("codex", "codex", "1.5.0") == [next]
    assert ModelManifest.update_required("codex", "codex", "2.0.0") == []
    assert ModelManifest.update_required("codex", "codex", nil) == []
    assert ModelManifest.update_required("codex", "codex", "unknown") == []
    assert ModelManifest.update_required("grok", "grok", "1.0.0") == []
  end
end

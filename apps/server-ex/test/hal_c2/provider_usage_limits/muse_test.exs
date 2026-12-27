defmodule HalC2.ProviderUsageLimits.MuseTest do
  # Muse tells its quota to its threads only (upstream #33800), so what it said is kept
  # without a check, for as long as it is that account's.
  use ExUnit.Case, async: false

  alias HalC2.ProviderUsageLimits, as: Limits

  @moduletag :tmp_dir
  @quota %{
    "observedAtMs" => 2_000,
    "tier" => "Muse Pro",
    "window" => %{
      "usedPercent" => 41,
      "windowDurationMins" => 300,
      "resetsAtMs" => 4_070_908_800_000
    },
    "weekly" => %{"usedPercent" => 12, "resetsAtMs" => 4_070_908_800_000}
  }

  setup %{tmp_dir: dir} do
    previous = Application.get_env(:hal_c2, :home)
    path = System.get_env("PATH")
    Application.put_env(:hal_c2, :home, dir)
    # No provider CLI of this machine is found, so none is asked.
    System.put_env("PATH", dir)

    on_exit(fn ->
      System.put_env("PATH", path)

      if previous,
        do: Application.put_env(:hal_c2, :home, previous),
        else: Application.delete_env(:hal_c2, :home)
    end)

    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(HalC2.Settings)
    muse(%{"enabled" => true})
    start_supervised!(Limits)
    :sys.get_state(Limits)
    :ok
  end

  defp muse(entry) do
    {settings, version} = HalC2.Settings.get()
    {:ok, _} = HalC2.Settings.put(Map.put(settings, "providers", %{"muse" => entry}), version)
  end

  defp report(params) do
    Limits.muse_event("muse", params)
    :sys.get_state(Limits)
    used()
  end

  defp used,
    do: for(w <- (Limits.get("muse") || %{})["windows"] || [], do: {w["id"], w["usedPercent"]})

  defp label, do: Limits.put(%{"instanceId" => "muse", "auth" => %{}})["auth"]["label"]

  test "a check of the other providers keeps what Muse reported" do
    assert report(@quota) == [{"session", 41}, {"weekly", 12}]
    assert label() == "Muse Pro"
    :ok = Limits.refresh()
    :sys.get_state(Limits)
    assert used() == [{"session", 41}, {"weekly", 12}]
  end

  test "an older observation, from another thread's CLI, changes nothing" do
    report(@quota)
    older = put_in(@quota, ["window", "usedPercent"], 7)
    assert report(%{older | "observedAtMs" => 1_000}) == [{"session", 41}, {"weekly", 12}]
    assert report(%{older | "observedAtMs" => 3_000}) == [{"session", 7}, {"weekly", 12}]
  end

  test "a report without a percentage changes nothing" do
    assert report(%{"observedAtMs" => 1, "tier" => "Muse Pro", "window" => nil}) == []
    assert label() == nil
  end

  test "limits go with the settings they were reported under" do
    report(@quota)
    muse(%{"enabled" => true, "binaryPath" => "/elsewhere/muse"})
    :sys.get_state(Limits)
    assert {used(), label()} == {[], nil}

    report(@quota)
    muse(%{"enabled" => false})
    :sys.get_state(Limits)
    assert {used(), label()} == {[], nil}
    # A thread still running then reports to nobody.
    assert report(@quota) == []
  end
end

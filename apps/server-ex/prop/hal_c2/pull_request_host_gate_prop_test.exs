defmodule HalC2.PullRequestHostGatePropTest do
  @moduledoc """
  The law of `HalC2.PullRequests.host_plugin_on?/1`, the gate that puts
  GitHub and Forgejo pull requests behind their bundled plugins: after any
  sequence of turning the two plugins on and off, each host kind's gate
  matches its plugin's last switch, the two gates never move each other,
  and a kind no package serves is always on. The packages shipping bundled
  and running by default is in
  `test/hal_c2/pull_requests/host_plugin_gate_test.exs`.
  """

  use ExUnit.Case, async: false
  use PropCheck

  alias HalC2.Plugins
  alias HalC2.PullRequests

  @moduletag :tmp_dir
  @moduletag capture_log: true

  @packages Path.expand("../../../../plugins", __DIR__)
  @keys [:bundled_plugins, :bundled_packages, :bundled_packages_dir]
  @hosts ["github", "forgejo"]

  setup %{tmp_dir: dir} do
    saved = Map.new(@keys, &{&1, Application.fetch_env(:hal_c2, &1)})

    on_exit(fn ->
      for {key, value} <- saved do
        case value do
          {:ok, value} -> Application.put_env(:hal_c2, key, value)
          :error -> Application.delete_env(:hal_c2, key)
        end
      end
    end)

    Application.put_env(:hal_c2, :home, dir)
    Application.put_env(:hal_c2, :settings_check_ms, nil)
    Application.put_env(:hal_c2, :bundled_plugins, [])
    Application.put_env(:hal_c2, :bundled_packages, @hosts)
    Application.put_env(:hal_c2, :bundled_packages_dir, @packages)
    start_supervised!(HalC2.Settings)
    start_supervised!(Plugins)
    :ok
  end

  property "the gate follows each host plugin's own switch, and only its own" do
    forall ops <- list({elements(@hosts), boolean()}) do
      for id <- @hosts, do: switch(id, false)

      expected =
        Enum.reduce(ops, Map.new(@hosts, &{&1, false}), fn {id, on?}, model ->
          switch(id, on?)
          Map.put(model, id, on?)
        end)

      Enum.all?(@hosts, &(PullRequests.host_plugin_on?(&1) == expected[&1])) and
        PullRequests.host_plugin_on?("gitlab") and
        PullRequests.host_plugin_on?("unknown")
    end
  end

  defp switch(id, true),
    do: Plugins.handle("enable", %{"id" => id, "acceptPermissions" => []})

  defp switch(id, false), do: Plugins.handle("disable", %{"id" => id})
end

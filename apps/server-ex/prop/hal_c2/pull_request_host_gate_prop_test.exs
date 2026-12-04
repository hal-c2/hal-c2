defmodule HalC2.PullRequestHostGatePropTest do
  @moduledoc """
  The law of `HalC2.PullRequests.host_plugin_on?/1`, the gate that puts
  GitHub and Forgejo pull requests behind their bundled plugins: after any
  sequence of turning the two plugins on and off, each host kind's gate
  matches its plugin's last switch, the two gates never move each other,
  and a kind no package serves is always on. The gate map a listing
  reuses (`host_plugin_gates/1`) carries exactly the served kinds among
  its projects, with the same answers. The packages shipping bundled
  and running by default is in
  `test/hal_c2/pull_requests/host_plugin_gate_test.exs`.

  Each case runs against its own Settings and Plugins in its own scratch
  home (`HalC2.Prop`), so a switch one case left is no other case's start.
  """

  use ExUnit.Case, async: false
  use PropCheck

  alias HalC2.Plugins
  alias HalC2.PullRequests

  @moduletag capture_log: true

  @packages Path.expand("../../../../plugins", __DIR__)
  @hosts ["github", "forgejo"]

  property "the gate follows each host plugin's own switch, and only its own" do
    forall ops <- list({elements(@hosts), boolean()}) do
      in_case(fn ->
        for id <- @hosts, do: switch(id, false)

        expected =
          Enum.reduce(ops, Map.new(@hosts, &{&1, false}), fn {id, on?}, model ->
            switch(id, on?)
            Map.put(model, id, on?)
          end)

        Enum.all?(@hosts, &(PullRequests.host_plugin_on?(&1) == expected[&1])) and
          PullRequests.host_plugin_on?("gitlab") and
          PullRequests.host_plugin_on?("unknown")
      end)
    end
  end

  property "the gate map carries exactly the served kinds among its projects" do
    forall {ops, kinds} <-
             {list({elements(@hosts), boolean()}),
              list(elements(@hosts ++ ["gitlab", "unknown"]))} do
      in_case(fn ->
        for id <- @hosts, do: switch(id, false)

        expected =
          Enum.reduce(ops, Map.new(@hosts, &{&1, false}), fn {id, on?}, model ->
            switch(id, on?)
            Map.put(model, id, on?)
          end)

        projects = Enum.map(kinds, &%{kind: &1})
        gates = PullRequests.host_plugin_gates(projects)
        served = kinds |> Enum.uniq() |> Enum.filter(&(&1 in @hosts))

        gates == Map.new(served, &{&1, expected[&1]})
      end)
    end
  end

  # One case's own home and services, stopped before the case returns
  # (`prop/README.md`): PropEr runs it in a process of its own, where
  # ExUnit's `start_supervised` is unavailable.
  defp in_case(fun) do
    HalC2.Prop.scratch_home("pull-request-host-gate")
    HalC2.Prop.put_env(:settings_check_ms, nil)
    HalC2.Prop.put_env(:bundled_plugins, [])
    HalC2.Prop.put_env(:bundled_packages, @hosts)
    HalC2.Prop.put_env(:bundled_packages_dir, @packages)
    HalC2.Prop.start_services([HalC2.Settings, Plugins])
    result = fun.()
    HalC2.Prop.stop_services()
    result
  end

  defp switch(id, true),
    do: Plugins.handle("enable", %{"id" => id, "acceptPermissions" => []})

  defp switch(id, false), do: Plugins.handle("disable", %{"id" => id})
end

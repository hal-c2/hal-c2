defmodule HalC2.Steps.Plugins.GitHosts do
  @moduledoc """
  Steps for `features/plugins/git-hosts.feature`: the real `plugins/github`
  and `plugins/forgejo` packages shipped as bundled (copied from the
  checkout into the bundled directory `HalC2.Steps.Plugins.BundledPackages`
  uses), and the gate `HalC2.PullRequests.host_plugin_on?/1` follows.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.Steps.Plugins.Fixtures

  @checkout Path.expand("../../../../../plugins", __DIR__)

  step "the MC ships the real bundled package {string}", %{args: [id]} = context do
    root = Path.join(context.mc.home, "bundled")

    if context[:bundled_env] != true do
      saved =
        Map.new([:bundled_packages, :bundled_packages_dir, :bundled_plugins], fn key ->
          {key, Application.fetch_env(:hal_c2, key)}
        end)

      ExUnit.Callbacks.on_exit(fn ->
        for {key, value} <- saved do
          case value do
            {:ok, value} -> Application.put_env(:hal_c2, key, value)
            :error -> Application.delete_env(:hal_c2, key)
          end
        end
      end)

      Application.put_env(:hal_c2, :bundled_plugins, [])
      Application.put_env(:hal_c2, :bundled_packages_dir, root)
    end

    packages = Enum.uniq((Application.get_env(:hal_c2, :bundled_packages) || []) ++ [id])
    Application.put_env(:hal_c2, :bundled_packages, packages)

    File.mkdir_p!(root)
    File.cp_r!(Path.join(@checkout, id), Path.join(root, id))
    context |> Fixtures.ensure() |> Map.put(:bundled_env, true) |> Map.put(:plugin, id)
  end

  step "{string} is listed as bundled and running", %{args: [id]} = context do
    assert %{"source" => "bundled", "bundled" => true, "status" => "running"} =
             Fixtures.entry(id)

    context
  end

  step "pull requests on {string} are gated off", %{args: [kind]} = context do
    refute HalC2.PullRequests.host_plugin_on?(kind)
    context
  end

  step "pull requests on {string} are gated on", %{args: [kind]} = context do
    assert HalC2.PullRequests.host_plugin_on?(kind)
    context
  end
end

defmodule HalC2.Steps.Plugins.ThemeEditor do
  @moduledoc """
  Steps for `features/plugins/theme-editor.feature`: the real package in the
  repository's `plugins/theme-editor`, shipped as a bundled package (its id
  is in `priv/bundled-plugins.txt`, and a checkout's `plugins/` is where
  `HalC2.Plugins.Bundled.package_dirs/0` finds it here). The plugin has no
  MC code and asks for nothing, so the steps only have to start the host;
  listing, running and turning it off are the bundled-packages steps'.
  """
  use Cucumber.StepDefinition

  alias HalC2.Steps.Plugins.Fixtures

  step "the MC ships the Theme editor plugin", context do
    Fixtures.ensure(context)
  end
end

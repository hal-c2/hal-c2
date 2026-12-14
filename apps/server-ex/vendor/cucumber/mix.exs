defmodule Cucumber.MixProject do
  use Mix.Project

  # cucumber 1.0.0 from Hex with one patch (see PATCH.md), vendored so the MC's feature
  # runner reads empty table cells as "".
  def project do
    [
      app: :cucumber,
      version: "1.0.0",
      elixir: "~> 1.18",
      elixirc_paths: ["lib"],
      deps: [{:nimble_parsec, "~> 1.4"}, {:igniter, "~> 0.6", optional: true}]
    ]
  end

  def application, do: [extra_applications: [:logger]]
end

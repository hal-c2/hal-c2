defmodule HalC2.TestHomeRestoreTest do
  use ExUnit.Case, async: true

  # `config/config.exs` gives the test environment a `:home`. A test that ends by
  # deleting it leaves every later test in the chunk without one (#3032); set it
  # with `HalC2.Test.Mc.World.put_app_env/2`, which puts the old value back.
  test "no test deletes :home unconditionally on exit" do
    offenders =
      for file <- Path.wildcard(Path.join(__DIR__, "**/*.exs")),
          {line, number} <- file |> File.read!() |> String.split("\n") |> Enum.with_index(1),
          String.trim(line) in ["Application.delete_env(:hal_c2, :home)", on_exit_delete()] do
        "#{Path.relative_to(file, __DIR__)}:#{number}"
      end

    assert offenders == []
  end

  defp on_exit_delete, do: "on_exit(fn -> Application.delete_env(:hal_c2, :home) end)"
end

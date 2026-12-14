defmodule HalC2.FeaturesRunnerTest do
  # The feature runner's own plumbing: what it parses, loads and sends (#2638, #2485, #2639).
  use ExUnit.Case, async: true

  alias HalC2.Test.Mc

  test "an empty table cell in the middle of a row keeps its column" do
    source = """
    Feature: Cells
      Scenario: Empty
        Given a table
          | op     | value | note |
          | exists |       | x    |
          |        | 1     |      |
    """

    feature = Gherkin.Parser.parse(source)
    [%{steps: [%{datatable: table}]}] = feature.scenarios

    assert table == [
             ["op", "value", "note"],
             ["exists", "", "x"],
             ["", "1", ""]
           ]
  end

  @tag :tmp_dir
  test "a step file reading an attribute it sets later fails to load", %{tmp_dir: dir} do
    file = Path.join(dir, "late_steps.exs")

    File.write!(file, """
    defmodule HalC2.FeaturesRunnerTest.LateSteps do
      use Cucumber.StepDefinition

      step "a late attribute", context do
        {:ok, Map.put(context, :value, @late)}
      end

      @late 5
    end
    """)

    error =
      assert_raise RuntimeError, fn ->
        HalC2.Test.Features.discover!(features: [], steps: [file], support: [])
      end

    assert error.message =~ "late_steps.exs:5"
    assert error.message =~ "@late"
  end

  @tag :tmp_dir
  test "a step file setting its attribute first loads", %{tmp_dir: dir} do
    file = Path.join(dir, "early_steps.exs")

    File.write!(file, """
    defmodule HalC2.FeaturesRunnerTest.EarlySteps do
      use Cucumber.StepDefinition

      @early 5

      step "an early attribute", context do
        {:ok, Map.put(context, :value, @early)}
      end
    end
    """)

    assert %{step_registry: registry} =
             HalC2.Test.Features.discover!(features: [], steps: [file], support: [])

    assert map_size(registry) == 1
  end

  test "Mc.request returns a 503 with retry-after as sent" do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)
    parent = self()

    server =
      spawn_link(fn ->
        {:ok, socket} = :gen_tcp.accept(listener)
        {:ok, _request} = :gen_tcp.recv(socket, 0, 5_000)

        :ok =
          :gen_tcp.send(
            socket,
            "HTTP/1.1 503 Service Unavailable\r\nretry-after: 30\r\ncontent-length: 4\r\nconnection: close\r\n\r\nbusy"
          )

        send(parent, :answered)
        :gen_tcp.close(socket)
      end)

    # `:httpc` would sit out the 30 seconds and send the request again.
    assert {503, headers, "busy"} = Mc.request(%{port: port}, :post, "/hook", json: %{a: 1})
    assert {"retry-after", "30"} in headers
    assert_received :answered
    refute_received :answered
    _ = server
  end
end

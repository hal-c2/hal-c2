defmodule HalC2.SkillScansTest do
  use ExUnit.Case, async: false

  alias HalC2.SkillScans

  setup do
    start_supervised!(SkillScans)
    :ok
  end

  # A scan that says it began and ends when told, with what it is told.
  defp scan(test) do
    fn ->
      send(test, {:scanning, self()})
      receive(do: ({:done, result} -> result))
    end
  end

  defp ask(test) do
    spawn(fn ->
      request = :gen_server.send_request(SkillScans, {:run, :api, scan(test)})
      send(test, :asked)
      {:reply, result} = :gen_server.receive_response(request, :infinity)
      send(test, {:answered, result})
    end)
  end

  test "callers share the running scan, which outlives the one that started it" do
    starter = ask(self())
    assert_receive :asked
    assert_receive {:scanning, scanner}
    ask(self())
    assert_receive :asked

    ref = Process.monitor(starter)
    Process.exit(starter, :kill)
    assert_receive {:DOWN, ^ref, :process, _, _}

    send(scanner, {:done, {:error, "no skills"}})
    assert_receive {:answered, {:error, "no skills"}}
    refute_received {:scanning, _}

    # A failed scan is not kept: the next caller scans again.
    ask(self())
    assert_receive {:scanning, again}
    send(again, {:done, :ok})
    assert_receive {:answered, :ok}
  end
end

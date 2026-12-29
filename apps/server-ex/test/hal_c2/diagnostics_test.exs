defmodule HalC2.DiagnosticsTest do
  use ExUnit.Case, async: true

  test "the MC's own processes are listed and can be signalled, but no others" do
    port = Port.open({:spawn_executable, "/bin/cat"}, [:binary])
    {:os_pid, pid} = Port.info(port, :os_pid)
    # Until the child execs, ps shows the kernel's placeholder name; an echo comes from
    # cat itself, so it has exec'd by then.
    Port.command(port, "ready\n")
    assert_receive {^port, {:data, "ready\n"}}, 10_000

    {:ok, %{"processes" => processes, "error" => %{"_tag" => "None"}}} =
      HalC2.Diagnostics.processes()

    assert [root | _] = processes
    assert root["depth"] == 0

    assert %{"startTimeMs" => started, "command" => "/bin/cat"} =
             Enum.find(processes, &(&1["pid"] == pid))

    # Not the process that was seen: it restarted, or never was ours.
    assert {:ok, %{"signaled" => false}} =
             HalC2.Diagnostics.signal(%{
               "pid" => pid,
               "startTimeMs" => started - 60_000,
               "signal" => "SIGKILL"
             })

    assert {:ok, %{"signaled" => false}} =
             HalC2.Diagnostics.signal(%{"pid" => 1, "startTimeMs" => 0, "signal" => "SIGKILL"})

    assert {:ok, %{"signaled" => true}} =
             HalC2.Diagnostics.signal(%{
               "pid" => pid,
               "startTimeMs" => started,
               "signal" => "SIGKILL"
             })
  end

  test "process commands redact authorization and credential values" do
    secrets =
      ["live-bearer", "token-value", "password-value", "api-key-value", "horse", "staple"] ++
        ["bracketed-secret", "marker-prefixed", "spaced-marker"]

    port =
      Port.open({:spawn_executable, "/bin/sh"}, [
        :binary,
        args: [
          "-c",
          ~s(while read line; do echo "$line"; done),
          ~s("Authorization":"Bearer live-bearer"),
          "--token=token-value",
          "--password=password-value",
          "--api-key=api-key-value",
          "--password",
          "correct horse",
          "token=battery staple",
          "--api-token=[bracketed-secret]",
          "--password=[REDACTED]marker-prefixed",
          "--token",
          "[REDACTED]spaced-marker",
          "--keep",
          "visible"
        ]
      ])

    {:os_pid, pid} = Port.info(port, :os_pid)
    Port.command(port, "ready\n")
    assert_receive {^port, {:data, "ready\n"}}, 10_000

    {:ok, %{"processes" => processes}} = HalC2.Diagnostics.processes()
    process = Enum.find(processes, &(&1["pid"] == pid))
    assert process["command"] =~ "Bearer [REDACTED]"
    assert process["command"] =~ "token=[REDACTED]"
    assert process["command"] =~ "password=[REDACTED]"
    assert process["command"] =~ "api-key=[REDACTED]"
    assert process["command"] =~ "--keep visible"
    refute Enum.any?(secrets, &String.contains?(process["command"], &1))

    assert {:ok, %{"signaled" => true}} =
             HalC2.Diagnostics.signal(%{
               "pid" => pid,
               "startTimeMs" => process["startTimeMs"],
               "signal" => "SIGKILL"
             })
  end

  test "Pi's split argv has its credential values redacted without eating other options" do
    {:ok, argv} =
      HalC2.Pi.resolve_launch_args(
        "--api-key=pi-secret --model openai/gpt-5 --password=password-secret"
      )

    argv =
      argv ++
        [
          "--api-token",
          "api-token-secret",
          "--authorization",
          "authorization-secret",
          "--token",
          "token-secret",
          "--password",
          "--offline"
        ]

    port =
      Port.open({:spawn_executable, "/bin/sh"}, [
        :binary,
        args: ["-c", ~s(while read line; do echo "$line"; done)] ++ argv
      ])

    {:os_pid, pid} = Port.info(port, :os_pid)
    Port.command(port, "ready\n")
    assert_receive {^port, {:data, "ready\n"}}, 10_000

    {:ok, %{"processes" => processes}} = HalC2.Diagnostics.processes()
    process = Enum.find(processes, &(&1["pid"] == pid))

    for secret <- ~w(pi-secret password-secret api-token-secret authorization-secret token-secret),
        do: refute(String.contains?(process["command"], secret))

    assert process["command"] =~ "--api-key [REDACTED]"
    assert process["command"] =~ "--model openai/gpt-5"
    assert process["command"] =~ "--password=[REDACTED]"
    assert process["command"] =~ "--password --offline"

    assert {:ok, %{"signaled" => true}} =
             HalC2.Diagnostics.signal(%{
               "pid" => pid,
               "startTimeMs" => process["startTimeMs"],
               "signal" => "SIGKILL"
             })
  end

  test "a process is of the thread of the nearest program at or above it" do
    rows =
      for {pid, ppid} <- [{1, 0}, {2, 1}, {3, 2}, {4, 3}, {5, 2}, {6, 1}, {7, 6}],
          do: %{pid: pid, ppid: ppid}

    # 3 is a program of no thread, or one several share: nor is what it started t1's.
    assert HalC2.Diagnostics.threads(rows, %{2 => "t1", 3 => nil, 7 => "t2"}) ==
             %{1 => nil, 2 => "t1", 3 => nil, 4 => nil, 5 => "t1", 6 => nil, 7 => "t2"}
  end

  test "the sampler's own ps is not listed as one of the MC's processes" do
    {:ok, %{"processes" => processes}} = HalC2.Diagnostics.processes()
    refute Enum.any?(processes, &String.contains?(&1["command"], " -axo pid="))
  end

  test "host memory is read" do
    assert {:ok, %{"totalMemoryBytes" => total, "availableMemoryBytes" => available}} =
             HalC2.Diagnostics.host()

    assert total > 0 and available > 0 and available <= total
  end

  test "a history request is held to a window of up to an hour and buckets of a second or more" do
    assert HalC2.Diagnostics.history_bounds(3 * 3_600_000, 60_000) == {3_600_000, 60_000}
    assert HalC2.Diagnostics.history_bounds(100, 100) == {1_000, 1_000}
    assert HalC2.Diagnostics.history_bounds(600_000, 3_600_000) == {600_000, 600_000}
    assert HalC2.Diagnostics.history_bounds(600_000, 10) == {600_000, 1_000}
  end

  test "a counter adds what it moved, but not backwards or across a long gap" do
    assert HalC2.Diagnostics.counter_delta(100, 160, 5_000) == 60
    assert HalC2.Diagnostics.counter_delta(160, 100, 5_000) == 0
    assert HalC2.Diagnostics.counter_delta(100, 160, 90_000) == 0
  end

  test "a history request with a fractional or non-numeric size is truncated, not crashed on" do
    assert HalC2.Diagnostics.history_bounds(600_000.9, 1_500.7) == {600_000, 1_500}
    assert HalC2.Diagnostics.history_bounds("x", nil) == {1_000, 1_000}
  end

  # A payload missing a field, or with one of the wrong type, is a bad request: refused
  # with a message the client can show, never a crash in the MC's log.
  test "a process signal without its pid, start time or signal is refused" do
    for input <- [
          %{},
          %{"pid" => 123, "signal" => "SIGINT"},
          %{"pid" => "123", "startTimeMs" => 0, "signal" => "SIGINT"},
          %{"pid" => 123, "startTimeMs" => "0", "signal" => "SIGINT"},
          %{"pid" => 0, "startTimeMs" => 0, "signal" => "SIGINT"},
          []
        ] do
      assert {:error, "server.signalProcess needs a pid, startTimeMs and signal"} =
               HalC2.Rpc.handle("server.signalProcess", input)
    end
  end

  test "a process's resource history without its window is refused" do
    for input <- [%{}, %{"windowMs" => 60_000}, %{"bucketMs" => 1_000}, []] do
      assert {:error, "server.getProcessResourceHistory needs a windowMs and a bucketMs"} =
               HalC2.Rpc.handle("server.getProcessResourceHistory", input)
    end
  end

  test "the MC's resource telemetry history without its window is refused" do
    for input <- [%{}, %{"windowMs" => 60_000}, %{"bucketMs" => 1_000}, []] do
      assert {:error, "server.getResourceTelemetryHistory needs a windowMs and a bucketMs"} =
               HalC2.Rpc.handle("server.getResourceTelemetryHistory", input)
    end
  end
end

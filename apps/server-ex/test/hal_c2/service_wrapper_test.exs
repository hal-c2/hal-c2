defmodule HalC2.ServiceWrapperTest do
  # `rel/overlays/bin/hal-c2-service` waiting for space before each start (upstream #25924).
  use ExUnit.Case, async: true
  import HalC2.Test.Shell
  alias HalC2.Test.ServiceWrapper, as: Wrapper

  @moduletag :tmp_dir
  @short 65_535
  @enough 65_536

  setup %{tmp_dir: dir} do
    home = Path.join(dir, "a home")
    File.mkdir_p!(Path.join(home, "data"))
    wrapper = Wrapper.new(dir)
    for place <- [home, Path.join(home, "data")], do: Wrapper.free(wrapper, place, @enough)
    %{wrapper: wrapper, home: home}
  end

  test "64 MiB free is enough, and is asked for once a start", %{wrapper: wrapper, home: home} do
    assert Wrapper.run(wrapper, ["--home-dir", home]) == {"", 0}
    assert Wrapper.events(wrapper) == ["start"]
  end

  test "the database's own disk counts when it is linked there", %{
    wrapper: wrapper,
    home: home
  } do
    database = Path.join(home, "data/hal-c2.sqlite")
    File.write!(Path.join(wrapper.dir, "other.sqlite"), "")
    File.ln_s!(Path.join(wrapper.dir, "other.sqlite"), database)
    Wrapper.free(wrapper, database, @short)

    Wrapper.on_sleep(
      wrapper,
      "[ $count -lt 3 ] || #{Wrapper.free_script(wrapper, database, @enough)}"
    )

    assert {said, 0} = Wrapper.run(wrapper, ["--home-dir", home])
    assert Wrapper.events(wrapper) == ["sleep 30", "sleep 30", "sleep 30", "start"]
    # Said once, however long the wait.
    assert [line] = String.split(said, "\n", trim: true)
    assert line =~ "less than 64 MiB is free at #{database}, so the MC waits."
  end

  test "a home that is not there yet is asked about where it will be", %{wrapper: wrapper} do
    Wrapper.free(wrapper, wrapper.dir, @short)
    Wrapper.on_sleep(wrapper, Wrapper.free_script(wrapper, wrapper.dir, @enough))
    assert {_, 0} = Wrapper.run(wrapper, ["--base-dir", Path.join(wrapper.dir, "new/home")])
    assert Wrapper.events(wrapper) == ["sleep 30", "start"]
  end

  test "space that cannot be read holds nothing up", %{wrapper: wrapper} do
    unread = Path.join(wrapper.dir, "unread")
    File.mkdir_p!(unread)
    assert Wrapper.run(wrapper, ["--home-dir", unread]) == {"", 0}
    Wrapper.free(wrapper, unread, "-")
    assert Wrapper.run(wrapper, ["--home-dir", unread]) == {"", 0}
    assert Wrapper.events(wrapper) == ["start", "start"]
  end

  test "a stop ends the wait without a start", %{wrapper: wrapper, home: home} do
    Wrapper.free(wrapper, home, @short)
    waiting = Path.join(wrapper.dir, "waiting")
    {_, 0} = System.cmd("mkfifo", [waiting])
    # The real sleep this time, longer than the test may take.
    Wrapper.on_sleep(wrapper, "echo > #{sh(waiting)}; exec /bin/sleep 300")

    port =
      Port.open({:spawn_executable, "/bin/sh"}, [
        :exit_status,
        :binary,
        :stderr_to_stdout,
        args: [Wrapper.path(wrapper), "--home-dir", home],
        env:
          for(
            {name, value} <- Wrapper.env(wrapper),
            do: {to_charlist(name), if(value, do: to_charlist(value), else: false)}
          )
      ])

    {:os_pid, pid} = Port.info(port, :os_pid)
    {_, 0} = System.cmd("cat", [waiting])
    {_, 0} = System.cmd("kill", ["-TERM", "#{pid}"])
    assert_receive {^port, {:exit_status, 0}}, 30_000
    assert Wrapper.events(wrapper) == ["sleep 30"]
  end
end

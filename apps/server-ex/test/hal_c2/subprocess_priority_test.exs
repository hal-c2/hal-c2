defmodule HalC2.Subprocess.PriorityTest do
  # Changes app env the agent's exec chain reads.
  use ExUnit.Case, async: false

  alias HalC2.Subprocess.Priority

  setup do
    on_exit(fn -> Application.delete_env(:hal_c2, :agent_nice_probe) end)
  end

  # The nice a program started through `Priority.wrap/1` reports for itself, and the one a
  # program started without it inherits.
  defp nices do
    own = ["sh", "-c", "ps -o nice= -p $$"]
    {wrapped, 0} = run(Priority.wrap(own))
    {plain, 0} = run(own)
    {wrapped, plain}
  end

  defp run([cmd | args]) do
    {out, status} = System.cmd(cmd, args)
    {out |> String.trim() |> String.to_integer(), status}
  end

  test "an agent inheriting a raised nice starts at 10 above where it would be" do
    Application.put_env(:hal_c2, :agent_nice_probe, "echo -4")
    {wrapped, plain} = nices()
    assert wrapped == min(plain + 14, 19)
  end

  test "an agent inheriting nice 10 or more keeps it" do
    Application.put_env(:hal_c2, :agent_nice_probe, "echo 15")
    {wrapped, plain} = nices()
    assert wrapped == plain
  end

  test "an inherited nice that cannot be read counts as 0" do
    Application.put_env(:hal_c2, :agent_nice_probe, "false")
    {wrapped, plain} = nices()
    assert wrapped == min(plain + 10, 19)
  end

  @tag :tmp_dir
  test "an agent still starts when nice is not on PATH", %{tmp_dir: dir} do
    Application.put_env(:hal_c2, :agent_nice_probe, "echo -4")
    File.ln_s!(System.find_executable("sh"), Path.join(dir, "sh"))
    [cmd | args] = Priority.wrap(["sh", "-c", "echo started"])

    assert {"started\n", 0} = System.cmd(cmd, args, env: [{"PATH", dir}])
  end

  test "the program keeps the pid it was started with" do
    {out, 0} =
      System.cmd("sh", [
        "-c",
        ~S(echo $$; exec "$@"),
        "sh" | Priority.wrap(["sh", "-c", "echo $$"])
      ])

    [outer, inner] = String.split(out, "\n", trim: true)
    assert outer == inner
  end
end

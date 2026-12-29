defmodule HalC2.EnvironmentIdTest do
  use ExUnit.Case, async: false

  alias HalC2.Environment
  alias HalC2.Test.Env

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    Env.put_app(:home, dir)
    :persistent_term.erase({Environment, :id})
    on_exit(fn -> :persistent_term.erase({Environment, :id}) end)
    %{id_file: Path.join(HalC2.Paths.data_dir(), "environment-id")}
  end

  # Each used to keep an id of its own: clients paired with one the next start did not have.
  test "everyone who finds no id gets the one that is kept", %{id_file: file} do
    ids = ask_at_once(16)

    assert [id] = Enum.uniq(ids)
    assert File.read!(file) == id
    assert File.ls!(Path.dirname(file)) == ["environment-id"]
  end

  test "an empty file is a write cut short, not an id", %{id_file: file} do
    File.mkdir_p!(Path.dirname(file))
    File.write!(file, "")

    assert [id] = Enum.uniq(ask_at_once(16))
    assert id != ""
    assert File.read!(file) == id
  end

  test "an id that is there is kept", %{id_file: file} do
    File.mkdir_p!(Path.dirname(file))
    File.write!(file, "env-1\n")

    assert Environment.id() == "env-1"
    assert File.read!(file) == "env-1\n"
  end

  test "a link to a file that is gone is refused by name, not waited for", %{id_file: file} do
    File.mkdir_p!(Path.dirname(file))
    File.ln_s!("gone-id", file)

    assert_raise RuntimeError, ~r/environment-id links to gone-id, which does not exist/, fn ->
      Environment.id()
    end

    assert File.ls!(Path.dirname(file)) == ["environment-id"]
  end

  # All held at the start, so they find the same home.
  defp ask_at_once(count) do
    tasks =
      for _ <- 1..count do
        Task.async(fn ->
          receive do
            :go -> Environment.id()
          end
        end)
      end

    for task <- tasks, do: send(task.pid, :go)
    Task.await_many(tasks)
  end
end

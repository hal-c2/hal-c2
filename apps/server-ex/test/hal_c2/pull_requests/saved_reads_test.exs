defmodule HalC2.PullRequests.SavedReadsTest do
  use ExUnit.Case, async: false

  alias HalC2.PullRequests.{Identities, Reads, SavedReads}
  alias HalC2.Test.Env

  @moduletag :tmp_dir
  @now 1_800_000_000_000
  @token_digest "the digest of a token"
  @key {{{"github.com", @token_digest}, nil}, "github.com", "acme/shop", 42, :detail}
  @diff put_elem(@key, 4, {:diff, nil})

  setup %{tmp_dir: home} do
    Env.put_app(:home, home)
    Env.put_app(:save_pull_request_reads, true)
    clock(@now)
    start_supervised!({HalC2.Store, path: Path.join(home, "hal-c2.sqlite")})
    start_supervised!(Reads)
    :ok
  end

  defp clock(at), do: Env.put_app(:pull_requests_clock, fn -> at end)

  defp stop, do: stop_supervised!(Reads)

  defp restart(meanwhile \\ fn -> :ok end) do
    stop()
    meanwhile.()
    start_supervised!(Reads)
  end

  defp keep(key, value \\ %{"title" => "Tax"}, at \\ @now),
    do: Reads.put(key, at, value, Reads.token())

  defp held(key), do: Reads.last_good(key, @now, 600_000)
  defp file, do: Path.join(SavedReads.dir(), "reads")

  test "what is kept comes back after a restart, as old as it was, and once" do
    keep(@key, %{"title" => "Tax"}, @now - 5_000)
    restart()
    assert held(@key) == {:ok, %{"title" => "Tax"}, @now - 5_000}
    assert Reads.size() == {1, byte_size(:erlang.term_to_binary(%{"title" => "Tax"}))}
    refute File.exists?(SavedReads.dir())

    # A crash saves nothing, and what the start before it read is not read again.
    Process.exit(Process.whereis(Reads), :kill)
    restart()
    assert held(@key) == nil
  end

  test "who is signed in comes back with it, for what is left of its ten minutes" do
    on_exit(&Identities.forget/0)
    Identities.forget()
    ask = fn -> Identities.believed("github", "github.com", "digest", fn -> {:ok, "new"} end) end
    Identities.believed("github", "github.com", "digest", fn -> {:ok, "octo"} end)
    # A tool's sign-ins are held there too, and stay in memory.
    Identities.believed("signed-in-hosts", nil, nil, fn -> {:ok, %{token: "secret"}} end)
    keep(@key)
    restart(&Identities.forget/0)
    assert ask.() == {:ok, "octo"}

    assert Identities.held("signed-in-hosts", nil, nil) == :miss

    aged = Identities.aged()
    Identities.forget()
    Identities.restore(aged, 600_000)
    assert ask.() == {:ok, "new"}
  end

  test "the file is its owner's alone and says nothing of what is in it" do
    keep(@diff, "+const secret = 1;")
    stop()
    assert %{mode: mode} = File.stat!(file())
    assert Bitwise.band(mode, 0o777) == 0o600
    assert Bitwise.band(File.stat!(SavedReads.dir()).mode, 0o777) == 0o700
    saved = File.read!(file())
    for text <- ["const secret", @token_digest, "acme/shop"], do: refute(saved =~ text)
  end

  test "an expired detail comes back as one only a failed read may show" do
    keep(@key)
    Reads.expire("github.com", "acme/shop", 42)
    restart()
    assert {:ok, _, @now} = held(@key)
    assert {:ok, :new, _} = Reads.fetch(@key, @now, 15_000, fn -> {:ok, :new} end)
  end

  test "what is too old to answer anything is not saved" do
    keep(@key, 1, @now - 700_000)
    stop()
    refute File.exists?(SavedReads.dir())
  end

  test "a pull request that changed after the reads were saved takes them along" do
    for change <- [
          fn -> Reads.forget("github.com", "acme/shop", 42) end,
          fn -> Reads.expire_all() end,
          fn -> Reads.follow("github.com", "acme/shop", 42, %{}, @now) end
        ] do
      keep(@key)

      restart(fn ->
        assert Reads.holding?()
        change.()
      end)

      assert held(@key) == nil
    end
  end

  test "a value read before a restart is not kept after it" do
    token = Reads.token()
    restart()
    Reads.put(@key, @now, 1, token)
    assert held(@key) == nil
  end

  test "a file that is cut short, edited or another's is not read" do
    for spoil <- [
          &binary_part(&1, 0, byte_size(&1) - 1),
          &binary_part(&1, 0, 10),
          fn _ -> "" end,
          fn <<first, rest::binary>> -> <<Bitwise.bxor(first, 1), rest::binary>> end,
          fn _ ->
            :erlang.term_to_binary([{@key, {nil, @now, :erlang.term_to_binary(1)}, false}])
          end
        ] do
      keep(@key)
      restart(fn -> File.write!(file(), spoil.(File.read!(file()))) end)
      assert held(@key) == nil
      assert Reads.size() == {0, 0}
    end
  end

  test "a file from before the last one saved is not read" do
    keep(@key)
    stop()
    older = File.read!(file())
    start_supervised!(Reads)
    keep(@diff)
    restart(fn -> File.write!(file(), older) end)
    assert held(@key) == nil
    assert held(@diff) == nil
  end

  test "decoding makes no atom and no function" do
    atom = "never_an_atom_#{System.unique_integer([:positive])}"
    new = <<131, 119, byte_size(atom), atom::binary>>
    assert_raise ArgumentError, fn -> SavedReads.decode(new) end
    assert_raise ArgumentError, fn -> SavedReads.decode(:erlang.term_to_binary(&File.rm/1)) end
    # An answer with one is left out, and the rest comes back.
    SavedReads.save([
      {@key, {nil, @now, new}, false},
      {@diff, {nil, @now, :erlang.term_to_binary(1)}, false}
    ])

    Process.exit(Process.whereis(Reads), :kill)
    restart()
    assert held(@key) == nil
    assert held(@diff) == {:ok, 1, @now}
  end

  # The folder has a file in it, so neither can be removed or written.
  defp lock_folder do
    File.mkdir_p!(SavedReads.dir())
    File.write!(Path.join(SavedReads.dir(), "other"), "")
    File.chmod!(SavedReads.dir(), 0o500)
    on_exit(fn -> File.chmod(SavedReads.dir(), 0o700) end)
  end

  def refuse(:change_meta, _key), do: raise("the disk is read-only")
  def refuse(_stage, _id), do: :ok

  test "a folder that cannot be written leaves the reads in memory" do
    lock_folder()
    restart()
    keep(@key)
    assert {:ok, _, _} = held(@key)
    restart()
    assert held(@key) == nil
    keep(@key)
    assert {:ok, _, _} = held(@key)
  end

  test "a file that cannot be removed is still read only once" do
    keep(@key)
    restart(&lock_folder/0)
    assert {:ok, _, _} = held(@key)
    Reads.forget("github.com", "acme/shop", 42)
    restart()
    assert File.exists?(file())
    assert held(@key) == nil
  end

  test "nothing is kept while what was saved can be neither read once nor removed" do
    keep(@key)

    restart(fn ->
      lock_folder()
      Env.put_app(:store_hook, {__MODULE__, :refuse, []})
    end)

    assert held(@key) == nil
    keep(@diff)
    assert held(@diff) == nil
    Reads.forget("github.com", "acme/shop", 42)
    keep(@diff)
    assert held(@diff) == nil

    # The first drop that can remove it ends that.
    Application.delete_env(:hal_c2, :store_hook)
    Reads.forget("github.com", "acme/shop", 42)
    keep(@diff)
    assert held(@diff) == {:ok, %{"title" => "Tax"}, @now}
    File.chmod!(SavedReads.dir(), 0o700)
    Process.exit(Process.whereis(Reads), :kill)
    restart()
    assert held(@key) == nil
  end

  test "a state from before an update is saved at the next stop too" do
    old = Reads |> :sys.get_state() |> Map.delete(:stuck)
    assert {:ok, %{stuck: false}} = Reads.code_change("1", old, [])
    assert {:trap_exit, true} = Process.info(self(), :trap_exit)
  end
end

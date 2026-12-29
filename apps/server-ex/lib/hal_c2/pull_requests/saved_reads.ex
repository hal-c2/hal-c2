defmodule HalC2.PullRequests.SavedReads do
  @moduledoc """
  What `HalC2.PullRequests.Reads` kept when the MC stopped, for its next start: one file in
  the cache directory, written once at a clean stop (`save/1`) and gone once the next start
  has read it (`take/0`). An MC that crashed left none, and asks the hosts again. Whom the
  hosts said they were asked as (`HalC2.PullRequests.Identities`) goes along, as a pull
  request is shown with it.

  The file is sealed with a key made for it alone, which the MC's database has. So the file
  shows nobody the private repositories it is about or whom their hosts were asked as; one
  that was cut short, edited, left by another version or saved before the last one does not
  open; and to be rid of it, removing the file or the key is enough (`withdraw/0`).

  `config :hal_c2, save_pull_request_reads: false` keeps nothing between runs.
  """

  alias HalC2.{Paths, Store}
  alias HalC2.PullRequests.Identities

  require Logger

  @key "pullRequests.savedReads"
  @format 1
  # Over what `Reads` keeps at most, its keys included.
  @max_bytes 64 * 1024 * 1024
  @iv 12
  @tag 16

  @doc "Saves `entries`, any term without functions; with nothing saved the next start has none."
  def save([]), do: :ok

  def save(entries) do
    if on?() do
      {key, iv} = {:crypto.strong_rand_bytes(32), :crypto.strong_rand_bytes(@iv)}
      {sealed, tag} = seal(key, iv, :erlang.term_to_binary({now(), entries, Identities.aged()}))

      written =
        trying(fn ->
          Paths.mkdir_private!(dir())

          with :ok <- Paths.write_replace(file(), [iv, tag, sealed], 0o600),
               do: Store.change_metas([{@key, Base.encode64(key)}])
        end)

      if written != :ok do
        Logger.info("pull request reads were not kept for the next start: #{inspect(written)}")
        withdraw()
      end
    end

    :ok
  end

  @doc """
  The entries the last MC saved, which no later start is given again: `[]` when there are
  none to trust. `:stuck` when they can be neither read once and for all nor removed.
  """
  def take do
    if any?() do
      {at, entries, identities} = open()

      if withdraw() do
        # A clock set back since does not say how old they are.
        elapsed = now() - at
        if elapsed >= 0, do: Identities.restore(identities, elapsed)
        entries
      else
        :stuck
      end
    else
      []
    end
  end

  @doc "Whether something may be saved."
  def any?, do: on?() and not gone?(dir())

  @doc "Makes sure no start is given what was saved: whether that worked."
  # The folder is this module's own, in the MC's cache directory.
  # sobelow_skip ["Traversal.FileModule"]
  def withdraw do
    if on?() do
      File.rm_rf(dir())
      gone?(file()) or trying(fn -> Store.change_metas([{@key, nil}]) end) == :ok
    else
      true
    end
  end

  defp open do
    trying(fn ->
      with {:ok, <<iv::binary-size(@iv), tag::binary-size(@tag), sealed::binary>>} <-
             Paths.read_regular(file(), @max_bytes),
           {:ok, key} <- Base.decode64(Store.meta(Store.path(), @key) || ""),
           saved when is_binary(saved) <- unseal(key, iv, sealed, tag),
           do: decode(saved)
    end)
    |> case do
      {at, entries, identities} when is_integer(at) -> {at, entries, identities}
      _ -> {now(), [], []}
    end
  end

  @doc "The term in `binary`, or an error when it has a function or an atom new to this VM."
  def decode(binary), do: Plug.Crypto.non_executable_binary_to_term(binary, [:safe])

  defp seal(key, iv, plain),
    do: :crypto.crypto_one_time_aead(:aes_256_gcm, key, iv, plain, version(), @tag, true)

  defp unseal(key, iv, sealed, tag),
    do: :crypto.crypto_one_time_aead(:aes_256_gcm, key, iv, sealed, version(), tag, false)

  defp now, do: System.system_time(:millisecond)

  # Another version may have kept its answers in another shape.
  defp version, do: "pull-request-reads #{@format} #{Application.spec(:hal_c2, :vsn)}"

  # The database or the disk may be gone, and nothing here is worth a crash.
  defp trying(fun) do
    fun.()
  rescue
    error -> {:error, Exception.message(error)}
  catch
    :exit, _ -> {:error, "the database is not running"}
  end

  # One that cannot be looked at may be there.
  # sobelow_skip ["Traversal.FileModule"]
  defp gone?(path),
    do: match?({:error, reason} when reason in [:enoent, :enotdir], File.lstat(path))

  defp on?, do: Application.get_env(:hal_c2, :save_pull_request_reads, true)
  defp file, do: Path.join(dir(), "reads")

  @doc false
  def dir, do: Path.join(Paths.cache_dir(), "pull-request-reads")
end

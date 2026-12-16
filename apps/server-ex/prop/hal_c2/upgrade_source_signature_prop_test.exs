defmodule HalC2.UpgradeSourceSignaturePropTest do
  @moduledoc """
  The signature gate of `HalC2.Upgrade.Source` for a published version:
  however the cache's archive, checksum, `.minisig` and local-only mark
  are combined — put there signed, unsigned, badly signed or signed for
  another version by `put/3` (the operator's own way in), written
  directly as a download from the release URL or a peer would leave
  them, or taken away again — fetching the version unpacks only a bundle
  whose signature verifies for this version's file or that this MC's
  operator put here over these very bytes, and an offer to a peer is
  made only under a signature that verifies for this version's file. An
  unsigned, badly signed or other-version-signed published bundle is
  never installed and never forwarded. No peer or release URL answers
  here, so a refused fetch also drops the archive it refused (the
  failed download after it).
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.Minisign
  alias HalC2.Upgrade
  alias HalC2.Upgrade.Source

  @version "2.0.0"
  @platform "darwin-arm64"
  @markers ~w(a b c)

  property "only a verifiably signed or operator-put published bundle is fetched or offered",
    numtests: HalC2.Prop.numtests(100) do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            dir = HalC2.Prop.scratch_home("upgrade-source-signature")
            {:ok, _} = Application.ensure_all_started(:inets)

            key = Minisign.generate_key()
            public = Minisign.public_key_file(%{key_id: key.key_id, public_key: key.public_key})
            trusted = Application.get_env(:hal_c2, :minisign_public_key)
            Application.put_env(:hal_c2, :minisign_public_key, public)

            url = Application.get_env(:hal_c2, :upgrade_url)
            Application.put_env(:hal_c2, :upgrade_url, "http://127.0.0.1:1/{version}/{platform}")
            Process.put(:bundles, Map.new(@markers, &{&1, bundles(dir, &1, key)}))

            {history, state, result} =
              try do
                run_commands(__MODULE__, cmds)
              after
                if trusted,
                  do: Application.put_env(:hal_c2, :minisign_public_key, trusted),
                  else: Application.delete_env(:hal_c2, :minisign_public_key)

                if url,
                  do: Application.put_env(:hal_c2, :upgrade_url, url),
                  else: Application.delete_env(:hal_c2, :upgrade_url)

                File.rm_rf(dir)
              end

            (result == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  # --- model ------------------------------------------------------------------------

  # The marker of the archive in the cache, of the one its checksum file
  # is of, of the one the local-only mark covers (nil for none), and the
  # signature beside it: `:none`, `:bad` (present, verifying over nothing
  # here), `{:for, marker}` (a real signature over that marker's bytes,
  # naming this version's file), or `{:other_name, marker}` (a real
  # signature over that marker's bytes naming another version's file).
  def initial_state, do: %{archive: nil, sum: nil, sig: :none, local: nil}

  def command(_state) do
    frequency([
      {2, {:call, __MODULE__, :put_signed, [marker()]}},
      {2, {:call, __MODULE__, :put_unsigned, [marker()]}},
      {1, {:call, __MODULE__, :put_badly_signed, [marker()]}},
      {1, {:call, __MODULE__, :put_other_named, [marker()]}},
      {2, {:call, __MODULE__, :downloaded_signed, [marker()]}},
      {1, {:call, __MODULE__, :downloaded_other_named, [marker()]}},
      {2, {:call, __MODULE__, :downloaded_unsigned, [marker()]}},
      {1, {:call, __MODULE__, :rm_sig, []}},
      {1, {:call, __MODULE__, :corrupt_sig, []}},
      {1, {:call, __MODULE__, :rm_checksum, []}},
      {1, {:call, __MODULE__, :rm_local, []}},
      {4, {:call, __MODULE__, :fetch, []}},
      {3, {:call, __MODULE__, :offer, []}}
    ])
  end

  def precondition(_state, _call), do: true

  # A put writes the archive, its checksum and the operator's mark over
  # it, and keeps the signature that stood beside the bundle (if any).
  def next_state(_state, _result, {:call, _, :put_signed, [marker]}),
    do: %{archive: marker, sum: marker, sig: {:for, marker}, local: marker}

  def next_state(_state, _result, {:call, _, :put_unsigned, [marker]}),
    do: %{archive: marker, sum: marker, sig: :none, local: marker}

  def next_state(_state, _result, {:call, _, :put_badly_signed, [marker]}),
    do: %{archive: marker, sum: marker, sig: :bad, local: marker}

  def next_state(_state, _result, {:call, _, :put_other_named, [marker]}),
    do: %{archive: marker, sum: marker, sig: {:other_name, marker}, local: marker}

  # A download leaves the archive, its checksum and its signature; the
  # operator's mark is whatever a previous put left, over older bytes.
  def next_state(state, _result, {:call, _, :downloaded_signed, [marker]}),
    do: %{state | archive: marker, sum: marker, sig: {:for, marker}}

  def next_state(state, _result, {:call, _, :downloaded_unsigned, [marker]}),
    do: %{state | archive: marker, sum: marker, sig: :none}

  def next_state(state, _result, {:call, _, :downloaded_other_named, [marker]}),
    do: %{state | archive: marker, sum: marker, sig: {:other_name, marker}}

  def next_state(state, _result, {:call, _, :rm_sig, []}), do: %{state | sig: :none}
  def next_state(state, _result, {:call, _, :corrupt_sig, []}), do: %{state | sig: :bad}
  def next_state(state, _result, {:call, _, :rm_checksum, []}), do: %{state | sum: nil}
  def next_state(state, _result, {:call, _, :rm_local, []}), do: %{state | local: nil}

  # A refused fetch ends in the dead release URL, whose failure removes
  # the archive, its signature and the mark; the checksum file stays.
  def next_state(state, _result, {:call, _, :fetch, []}) do
    if fetchable?(state), do: state, else: %{state | archive: nil, sig: :none, local: nil}
  end

  def next_state(state, _result, _call), do: state

  def postcondition(state, {:call, _, :fetch, []}, result) do
    if fetchable?(state),
      do:
        match?({:ok, dir} when is_binary(dir), result) and
          marker_of(elem(result, 1)) == state.archive,
      else: match?({:error, %{"_tag" => "ServerSelfUpdateError"}}, result)
  end

  def postcondition(state, {:call, _, :offer, []}, result) do
    if offerable?(state),
      do: match?(%{"minisig" => signature} when is_binary(signature), result),
      else: result == nil
  end

  def postcondition(_state, _call, _result), do: true

  defp fetchable?(%{archive: archive, sum: sum, sig: sig, local: local}) do
    archive != nil and sum == archive and
      case sig do
        {:for, ^archive} -> true
        :none -> local == archive
        _ -> false
      end
  end

  defp offerable?(%{archive: archive, sum: sum, sig: sig}) do
    archive != nil and sum != nil and sig == {:for, archive}
  end

  defp marker, do: oneof(@markers)

  # --- commands --------------------------------------------------------------------

  def put_signed(marker), do: Source.put(@version, @platform, bundle(marker, :signed))
  def put_unsigned(marker), do: Source.put(@version, @platform, bundle(marker, :plain))

  def put_badly_signed(marker),
    do: Source.put(@version, @platform, bundle(marker, :badly_signed))

  def put_other_named(marker),
    do: Source.put(@version, @platform, bundle(marker, :other_named))

  def downloaded_signed(marker), do: download(marker, :signed)
  def downloaded_other_named(marker), do: download(marker, :other_named)
  def downloaded_unsigned(marker), do: download(marker, :plain)

  # What a download from a peer or the release URL leaves: the archive,
  # its checksum, and its signature when the source carried one.
  defp download(marker, flavour) do
    target = cached_archive()
    File.mkdir_p!(Path.dirname(target))
    File.cp!(bundle(marker, flavour), target)
    File.write!(target <> ".sha256", sha256(target))

    case File.read(bundle(marker, flavour) <> ".minisig") do
      {:ok, signature} -> File.write!(target <> ".minisig", signature)
      _ -> File.rm(target <> ".minisig")
    end
  end

  def rm_sig, do: File.rm(cached_archive() <> ".minisig")

  def corrupt_sig do
    File.mkdir_p!(Path.dirname(cached_archive()))
    File.write!(cached_archive() <> ".minisig", "untrusted comment: forged\nAAAA\n")
  end

  def rm_checksum, do: File.rm(cached_archive() <> ".sha256")
  def rm_local, do: File.rm(cached_archive() <> ".local")

  def fetch, do: Source.fetch(@version, @platform)
  def offer, do: Source.offer(@version, @platform)

  # --- helpers ---------------------------------------------------------------------

  defp marker_of(dir), do: (Upgrade.manifest(dir) || %{})["marker"]

  defp bundle(marker, flavour), do: Map.fetch!(Map.fetch!(Process.get(:bundles), marker), flavour)

  defp cached_archive,
    do: Path.join(Source.cache_dir(@version), Source.file_name(@version, @platform))

  # One archive per marker (the same bytes under every flavour, so a
  # signature or a mark over the marker is over those bytes), kept signed
  # for this version, plain, with a signature over other bytes, and
  # signed for another version's file.
  defp bundles(dir, marker, key) do
    manifest = JSON.encode!(%{"version" => @version, "marker" => marker})
    entry = {~c"releases/#{@version}/upgrade.json", manifest}

    Map.new([:signed, :plain, :badly_signed, :other_named], fn flavour ->
      archive = Path.join([dir, "bundles", marker, "#{flavour}.tar.gz"])
      File.mkdir_p!(Path.dirname(archive))
      :ok = :erl_tar.create(String.to_charlist(archive), [entry], [:compressed])
      {flavour, archive}
    end)
    |> tap(fn flavours ->
      # Every flavour must name the same bytes: make them copies of one.
      for {_flavour, archive} <- flavours, do: File.cp!(flavours.plain, archive)

      comment = "timestamp:1735689600\tfile:#{Source.file_name(@version, @platform)}"

      File.write!(
        flavours.signed <> ".minisig",
        Minisign.sign_file(flavours.signed, key, comment)
      )

      other_comment = "timestamp:1735689600\tfile:#{Source.file_name("1.0.0", @platform)}"

      File.write!(
        flavours.other_named <> ".minisig",
        Minisign.sign_file(flavours.other_named, key, other_comment)
      )

      other = Path.join([dir, "bundles", marker, "other-bytes"])
      File.write!(other, "not the bundle #{marker}")

      File.write!(
        flavours.badly_signed <> ".minisig",
        Minisign.sign_file(other, key, comment)
      )
    end)
  end

  defp sha256(path), do: Base.encode16(:crypto.hash(:sha256, File.read!(path)), case: :lower)
end

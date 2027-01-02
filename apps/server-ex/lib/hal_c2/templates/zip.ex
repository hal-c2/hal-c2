defmodule HalC2.Templates.Zip do
  @moduledoc """
  Unpacking and downloading an app template package zip (`templates.install`).

  Enforces the same security invariants as `HalC2.Plugins.Zip`:
    * Reads the central directory directly and checks every entry's local header
      name matches (prevents zip-slip header mismatch).
    * Refuses symlinks, absolute paths, `..` traversal, multiple root folders,
      or archives without `<id>/template.json`.
    * Bounds total inflated bytes against zip bombs.
    * Downloads over HTTPS only (or HTTP to `127.0.0.1` / `localhost`).
  """

  import Bitwise

  alias HalC2.Templates.Package

  @max_zip_bytes 50 * 1024 * 1024
  @max_unpacked_bytes 200 * 1024 * 1024
  @max_redirects 5
  @timeout 120_000
  @ignored "__MACOSX"

  @doc """
  Unpacks a template zip into `into` (which must not exist yet) and validates
  `<id>/template.json`. Returns `{:ok, dir}` or `{:error, message}` (cleaning up
  `into` on any failure).
  """
  def unpack(zip, into, opts \\ []) when is_binary(zip) do
    budget = Keyword.get(opts, :max_unpacked_bytes, @max_unpacked_bytes)

    with {:ok, entries} <- entries(zip),
         :ok <- refuse_links(entries),
         names = Enum.map(entries, & &1.name),
         :ok <- inside(names),
         {:ok, folder} <- one_folder(names),
         :ok <- has_manifest(names, folder),
         :ok <- fits(entries, budget),
         {:ok, entries} <- located(zip, entries),
         :ok <- write(zip, Enum.filter(entries, &kept?(&1.name)), into, budget) do
      dir = Path.join(into, folder)

      case Package.read(dir) do
        {:ok, _manifest, _rev} -> {:ok, dir}
        {:incompatible, _partial, message, _rev} -> refused(into, message)
        {:error, _partial, message, _rev} -> refused(into, message)
      end
    else
      {:error, message} -> refused(into, message)
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp refused(into, message) do
    File.rm_rf(into)
    {:error, message}
  end

  @doc """
  Downloads a template zip over HTTPS (or localhost HTTP for local dev/tests).
  """
  def download(url, opts \\ []) when is_binary(url) do
    get(url, Keyword.get(opts, :max_bytes, @max_zip_bytes), @max_redirects)
  end

  defp get(url, max, hops) do
    uri = URI.parse(url)

    if uri.scheme == "https" or (uri.scheme == "http" and uri.host in ["127.0.0.1", "localhost"]) do
      request = {to_charlist(url), [{~c"user-agent", ~c"hal-c2"}]}

      case :httpc.request(:get, request, http(), sync: false, stream: {:self, :once}) do
        {:ok, ref} -> receive_body(ref, url, max, hops)
        {:error, reason} -> {:error, "#{url} could not be reached: #{inspect(reason)}"}
      end
    else
      {:error, "A template is downloaded over https."}
    end
  end

  defp receive_body(ref, url, max, hops) do
    receive do
      {:http, {^ref, :stream_start, headers, pid}} ->
        if length_of(headers) > max do
          cancel(ref)
          too_big(url)
        else
          :httpc.stream_next(pid)
          stream(ref, pid, url, max, [], 0)
        end

      {:http, {^ref, {{_, 200, _}, _, body}}} when byte_size(body) <= max ->
        {:ok, body}

      {:http, {^ref, {{_, 200, _}, _, _}}} ->
        too_big(url)

      {:http, {^ref, {{_, status, _}, headers, _}}} when status in [301, 302, 303, 307, 308] ->
        redirect(url, header(headers, ~c"location"), max, hops)

      {:http, {^ref, {{_, status, _}, _, _}}} ->
        {:error, "#{url} answered #{status}."}

      {:http, {^ref, {:error, reason}}} ->
        {:error, "#{url} could not be reached: #{inspect(reason)}"}
    after
      @timeout ->
        cancel(ref)
        {:error, "#{url} could not be reached: timeout"}
    end
  end

  defp stream(ref, pid, url, max, chunks, total) do
    receive do
      {:http, {^ref, :stream, chunk}} ->
        total = total + byte_size(chunk)

        if total > max do
          cancel(ref)
          too_big(url)
        else
          :httpc.stream_next(pid)
          stream(ref, pid, url, max, [chunk | chunks], total)
        end

      {:http, {^ref, :stream_end, _headers}} ->
        {:ok, chunks |> Enum.reverse() |> IO.iodata_to_binary()}

      {:http, {^ref, {:error, reason}}} ->
        {:error, "#{url} could not be reached: #{inspect(reason)}"}
    after
      @timeout ->
        cancel(ref)
        {:error, "#{url} could not be reached: timeout"}
    end
  end

  defp redirect(_url, nil, _max, _hops), do: {:error, "Redirect without a location."}
  defp redirect(_url, _loc, _max, 0), do: {:error, "Too many redirects."}

  defp redirect(url, location, max, hops) do
    next = url |> URI.merge(to_string(location)) |> URI.to_string()
    get(next, max, hops - 1)
  end

  defp http do
    [
      autoredirect: false,
      connect_timeout: 15_000,
      timeout: @timeout,
      ssl: [
        verify: :verify_peer,
        cacerts: :public_key.cacerts_get(),
        depth: 4,
        customize_hostname_check: [match_fun: :public_key.pkix_verify_hostname_match_fun(:https)]
      ]
    ]
  end

  defp cancel(ref) do
    :httpc.cancel_request(ref)
    flush(ref)
  end

  # Drain messages httpc may have queued before the cancel reached it.
  defp flush(ref) do
    receive do
      {:http, {^ref, _}} -> flush(ref)
      {:http, {^ref, _, _}} -> flush(ref)
      {:http, {^ref, _, _, _}} -> flush(ref)
    after
      0 -> :ok
    end
  end

  defp too_big(url), do: {:error, "#{url} is larger than the template zip limit."}

  defp header(headers, name) do
    Enum.find_value(headers, fn {k, v} ->
      if String.downcase(to_string(k)) == to_string(name), do: v
    end)
  end

  defp length_of(headers) do
    case header(headers, ~c"content-length") do
      nil -> 0
      val -> val |> to_string() |> String.trim() |> Integer.parse() |> elem_int()
    end
  end

  defp elem_int({n, ""}) when n >= 0, do: n
  defp elem_int(_), do: 0

  # --- zip central directory parsing -----------------------------------------

  @eocd <<0x50, 0x4B, 0x05, 0x06>>
  @cd_sig <<0x50, 0x4B, 0x01, 0x02>>
  @lfh_sig <<0x50, 0x4B, 0x03, 0x04>>

  defp entries(zip) do
    with {:ok, cd_offset, cd_size, count} <- find_eocd(zip),
         true <-
           cd_offset + cd_size <= byte_size(zip) || {:error, "Corrupt zip central directory."},
         cd = binary_part(zip, cd_offset, cd_size) do
      parse_cd(cd, count, [])
    end
  end

  defp find_eocd(zip) do
    size = byte_size(zip)

    if size < 22 do
      {:error, "Not a valid zip archive."}
    else
      search_from = max(0, size - 65_557)
      window = binary_part(zip, search_from, size - search_from)

      case :binary.matches(window, @eocd) do
        [] ->
          {:error, "Not a valid zip archive."}

        matches ->
          {pos, _} = List.last(matches)
          eocd_start = search_from + pos

          case binary_part(zip, eocd_start, size - eocd_start) do
            <<@eocd, _disk::16-little, _cd_disk::16-little, _entries_disk::16-little,
              count::16-little, cd_size::32-little, cd_offset::32-little, _comment_len::16-little,
              _rest::binary>> ->
              {:ok, cd_offset, cd_size, count}

            _ ->
              {:error, "Corrupt zip end-of-central-directory record."}
          end
      end
    end
  end

  defp parse_cd(_bin, 0, acc), do: {:ok, Enum.reverse(acc)}

  defp parse_cd(
         <<@cd_sig, version_made::16-little, _v_needed::16-little, flags::16-little,
           method::16-little, _mtime::16-little, _mdate::16-little, crc::32-little,
           comp_size::32-little, uncomp_size::32-little, name_len::16-little,
           extra_len::16-little, comment_len::16-little, _disk::16-little, _int_attr::16-little,
           ext_attr::32-little, lfh_offset::32-little, rest::binary>>,
         remaining,
         acc
       )
       when byte_size(rest) >= name_len + extra_len + comment_len do
    <<name::binary-size(^name_len), _extra::binary-size(^extra_len),
      _comment::binary-size(^comment_len), tail::binary>> = rest

    entry = %{
      name: name,
      method: method,
      flags: flags,
      crc: crc,
      comp_size: comp_size,
      uncomp_size: uncomp_size,
      lfh_offset: lfh_offset,
      version_made: version_made,
      ext_attr: ext_attr
    }

    parse_cd(tail, remaining - 1, [entry | acc])
  end

  defp parse_cd(_, _, _), do: {:error, "Corrupt zip central directory entry."}

  defp refuse_links(entries) do
    has_link? =
      Enum.any?(entries, fn %{version_made: vm, ext_attr: attr} ->
        host_os = vm >>> 8
        unix_mode = attr >>> 16
        host_os in [3, 19] and (unix_mode &&& 0o170000) == 0o120000
      end)

    if has_link?, do: {:error, "Template zip must not contain symbolic links."}, else: :ok
  end

  defp kept?(name) do
    not (name == @ignored or String.starts_with?(name, @ignored <> "/"))
  end

  defp inside(names) do
    bad? =
      Enum.any?(names, fn name ->
        kept?(name) and
          (String.starts_with?(name, "/") or
             String.contains?(name, "\\") or
             String.contains?(name, <<0>>) or
             Enum.any?(String.split(name, "/"), &(&1 == "..")))
      end)

    if bad?, do: {:error, "Template zip contains an unsafe path."}, else: :ok
  end

  defp one_folder(names) do
    roots =
      names
      |> Enum.filter(&kept?/1)
      |> Enum.map(fn name ->
        case String.split(name, "/", parts: 2) do
          [folder, _] when folder != "" -> {:dir, folder}
          [file] -> {:file, file}
        end
      end)
      |> Enum.uniq()

    case roots do
      [{:dir, folder}] ->
        if Package.valid_slug?(folder),
          do: {:ok, folder},
          else: {:error, "Template folder name #{inspect(folder)} is not a valid slug."}

      [] ->
        {:error, "Template zip is empty."}

      _ ->
        {:error, "Template zip must contain a single top-level template directory."}
    end
  end

  defp has_manifest(names, folder) do
    expected = "#{folder}/template.json"
    if expected in names, do: :ok, else: {:error, "Template zip is missing #{expected}."}
  end

  defp fits(entries, budget) do
    total = Enum.reduce(entries, 0, &(&1.uncomp_size + &2))
    if total <= budget, do: :ok, else: {:error, "Template zip unpacks beyond size limit."}
  end

  defp located(zip, entries) do
    size = byte_size(zip)

    Enum.reduce_while(entries, {:ok, []}, fn entry, {:ok, acc} ->
      if not kept?(entry.name) do
        {:cont, {:ok, [entry | acc]}}
      else
        case read_local_header(zip, size, entry) do
          {:ok, data_offset} -> {:cont, {:ok, [Map.put(entry, :data_offset, data_offset) | acc]}}
          {:error, msg} -> {:halt, {:error, msg}}
        end
      end
    end)
    |> case do
      {:ok, list} -> {:ok, Enum.reverse(list)}
      err -> err
    end
  end

  defp read_local_header(zip, size, entry) do
    off = entry.lfh_offset

    if off + 30 > size do
      {:error, "Corrupt zip local header."}
    else
      case binary_part(zip, off, 30) do
        <<@lfh_sig, _v::16-little, _flags::16-little, method::16-little, _t::16-little,
          _d::16-little, _crc::32-little, _cs::32-little, _us::32-little, name_len::16-little,
          extra_len::16-little>> ->
          data_offset = off + 30 + name_len + extra_len

          cond do
            data_offset + entry.comp_size > size ->
              {:error, "Zip entry extends past archive end."}

            binary_part(zip, off + 30, name_len) != entry.name ->
              {:error, "Zip local header does not match central directory."}

            method != entry.method ->
              {:error, "Zip compression method mismatch."}

            true ->
              {:ok, data_offset}
          end

        _ ->
          {:error, "Invalid zip local header."}
      end
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp write(zip, entries, into, budget) do
    case File.mkdir_p(into) do
      :ok ->
        entries
        |> Enum.reduce_while({:ok, 0}, fn entry, {:ok, written} ->
          target = Path.join(into, entry.name)

          if String.ends_with?(entry.name, "/") do
            case File.mkdir_p(target) do
              :ok ->
                {:cont, {:ok, written}}

              {:error, reason} ->
                {:halt, {:error, "Could not create directory #{entry.name}: #{inspect(reason)}"}}
            end
          else
            raw = binary_part(zip, entry.data_offset, entry.comp_size)

            with :ok <- File.mkdir_p(Path.dirname(target)),
                 {:ok, data} <- inflate_bounded(entry.method, raw, budget - written),
                 :ok <- verify_entry_data(data, entry),
                 :ok <- File.write(target, data) do
              {:cont, {:ok, written + byte_size(data)}}
            else
              {:error, msg} when is_binary(msg) ->
                {:halt, {:error, msg}}

              {:error, reason} ->
                {:halt, {:error, "Could not unpack #{entry.name}: #{inspect(reason)}"}}
            end
          end
        end)
        |> case do
          {:ok, _} -> :ok
          err -> err
        end

      {:error, reason} ->
        {:error, "Could not prepare template staging directory: #{inspect(reason)}"}
    end
  end

  defp verify_entry_data(data, entry) do
    cond do
      byte_size(data) != entry.uncomp_size ->
        {:error, "Zip entry size does not match header."}

      :erlang.crc32(data) != entry.crc ->
        {:error, "Zip entry CRC mismatch."}

      true ->
        :ok
    end
  end

  defp inflate_bounded(0, raw, remaining) do
    if byte_size(raw) <= remaining,
      do: {:ok, raw},
      else: {:error, "Template zip unpacks beyond size limit."}
  end

  defp inflate_bounded(8, raw, remaining) do
    z = :zlib.open()

    try do
      :zlib.inflateInit(z, -15)
      inflate_loop(z, raw, remaining, [], 0)
    catch
      _, _ -> {:error, "Could not decompress zip entry."}
    after
      :zlib.close(z)
    end
  end

  defp inflate_bounded(method, _raw, _remaining),
    do: {:error, "Unsupported zip compression method #{method}."}

  defp inflate_loop(z, input, remaining, acc, total) do
    case :zlib.safeInflate(z, input) do
      {:continue, chunks} ->
        bin = IO.iodata_to_binary(chunks)
        new_total = total + byte_size(bin)

        if new_total > remaining do
          {:error, "Template zip unpacks beyond size limit."}
        else
          inflate_loop(z, <<>>, remaining, [bin | acc], new_total)
        end

      {:finished, chunks} ->
        bin = IO.iodata_to_binary(chunks)
        new_total = total + byte_size(bin)

        if new_total > remaining do
          {:error, "Template zip unpacks beyond size limit."}
        else
          {:ok, [bin | acc] |> Enum.reverse() |> IO.iodata_to_binary()}
        end
    end
  end
end

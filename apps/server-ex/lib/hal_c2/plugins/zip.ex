defmodule HalC2.Plugins.Zip do
  @moduledoc """
  A plugin package as a zip (`plugins.install`): one folder named for the package's
  id, holding its `plugin.json` and the package's files.

  `unpack/3` refuses a zip that is not exactly that before anything reaches the
  plugins directory: an entry outside the folder (`../`, an absolute path, a file
  beside the folder), a link, a second folder, no `plugin.json`, or a manifest
  `HalC2.Plugins.Package.read/1` refuses. `download/2` fetches one from an address.

  The zip is read here rather than with `:zip`, from its central directory: each
  entry's local header must name the same file (`:zip.extract/2` writes the local
  header's name, which a crafted zip makes differ from the one listed), and each
  entry is inflated a chunk at a time against what the zip may unpack to, since the
  sizes a zip declares can lie.
  """

  import Bitwise

  alias HalC2.Plugins.Package

  # As much as an upload may be (`HalC2.Attachments`), and what it may unpack to.
  @max_zip_bytes 50 * 1024 * 1024
  @max_unpacked_bytes 200 * 1024 * 1024
  # Redirects a download follows, each to an address that passes the same check.
  @max_redirects 5
  @timeout 120_000
  # What macOS adds to the zips it makes, beside the folder.
  @ignored "__MACOSX"

  @doc """
  Unpacks the package in `zip` under `into` (which must not exist yet) and checks
  it: `{:ok, dir}` with `dir` the package's folder, named for its id, or
  `{:error, message}` saying why it is not one package, with nothing left under
  `into`. `max_unpacked_bytes` bounds what it inflates to (200 MB).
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
        {:ok, _manifest, _sources, _hash} -> {:ok, dir}
        {:error, message, _hash} -> refused(into, message)
      end
    else
      {:error, message} -> refused(into, message)
    end
  end

  # `into` is the caller's own new directory.
  # sobelow_skip ["Traversal.FileModule"]
  defp refused(into, message) do
    File.rm_rf(into)
    {:error, message}
  end

  @doc """
  The zip at `url`: over https, or plain http to this machine only, and so for every
  address it redirects to. A body larger than an upload may be (`max_bytes`, 50 MB) is
  refused as it arrives.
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
      {:error, "A plugin is downloaded over https."}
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

  defp stream(ref, pid, url, max, chunks, got) do
    receive do
      {:http, {^ref, :stream, chunk}} when got + byte_size(chunk) > max ->
        cancel(ref)
        too_big(url)

      {:http, {^ref, :stream, chunk}} ->
        :httpc.stream_next(pid)
        stream(ref, pid, url, max, [chunk | chunks], got + byte_size(chunk))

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

  defp redirect(url, nil, _max, _hops), do: {:error, "#{url} redirects nowhere."}
  defp redirect(url, _to, _max, 0), do: {:error, "#{url} redirects too many times."}

  defp redirect(url, to, max, hops) do
    next = url |> URI.merge(to_string(to)) |> URI.to_string()

    case get(next, max, hops - 1) do
      {:error, "A plugin is downloaded over https."} ->
        {:error, "#{url} redirects to #{next}: a plugin is downloaded over https."}

      result ->
        result
    end
  end

  defp too_big(url), do: {:error, "#{url} serves more than a plugin zip may be."}

  defp cancel(ref) do
    :httpc.cancel_request(ref)
    flush(ref)
  end

  # What httpc sent before the cancel reached it.
  defp flush(ref) do
    receive do
      {:http, {^ref, _}} -> flush(ref)
      {:http, {^ref, _, _}} -> flush(ref)
      {:http, {^ref, _, _, _}} -> flush(ref)
    after
      0 -> :ok
    end
  end

  defp header(headers, name),
    do: Enum.find_value(headers, fn {key, value} -> :string.lowercase(key) == name && value end)

  defp length_of(headers) do
    with value when value != nil <- header(headers, ~c"content-length"),
         {bytes, ""} <- Integer.parse(to_string(value)) do
      bytes
    else
      _ -> 0
    end
  end

  defp http do
    [
      timeout: @timeout,
      connect_timeout: 15_000,
      autoredirect: false,
      ssl: [
        verify: :verify_peer,
        cacerts: :public_key.cacerts_get(),
        depth: 4,
        customize_hostname_check: [match_fun: :public_key.pkix_verify_hostname_match_fun(:https)]
      ]
    ]
  end

  # The entries of the zip's central directory, in order.
  defp entries(zip) do
    with [_ | _] = found <- :binary.matches(zip, <<0x50, 0x4B, 0x05, 0x06>>),
         {at, _} = List.last(found),
         <<_::binary-size(^at), _::binary-size(10), count::little-16, _::little-32,
           offset::little-32, _::binary>> <- zip,
         true <- offset <= byte_size(zip),
         {:ok, entries} <- entries(binary_part(zip, offset, byte_size(zip) - offset), count, []) do
      {:ok, entries}
    else
      _ -> {:error, "The file is not a zip."}
    end
  end

  defp entries(_rest, 0, entries), do: {:ok, Enum.reverse(entries)}

  defp entries(
         <<0x50, 0x4B, 0x01, 0x02, made::little-16, _needed::little-16, flags::little-16,
           method::little-16, _time::little-32, crc::little-32, packed::little-32,
           size::little-32, name_size::little-16, extra_size::little-16, comment_size::little-16,
           _::binary-size(4), external::little-32, offset::little-32,
           name::binary-size(name_size), _::binary-size(extra_size), _::binary-size(comment_size),
           rest::binary>>,
         count,
         entries
       ) do
    entry = %{
      name: name,
      flags: flags,
      method: method,
      crc: crc,
      packed: packed,
      size: size,
      offset: offset,
      # A Unix zip marks a symbolic link in the mode it keeps; `:zip` reads only the
      # permission bits of it, so it lists a link as a file.
      link?: made >>> 8 == 3 and (external >>> 16 &&& 0o170000) == 0o120000
    }

    entries(rest, count - 1, [entry | entries])
  end

  defp entries(_rest, _count, _entries), do: :error

  # Each entry's data, found through its local header, which must name the entry the
  # central directory lists.
  defp located(zip, entries) do
    Enum.reduce_while(entries, {:ok, []}, fn entry, {:ok, done} ->
      case local(zip, entry) do
        {:ok, located} -> {:cont, {:ok, [located | done]}}
        {:error, message} -> {:halt, {:error, message}}
      end
    end)
    |> case do
      {:ok, done} -> {:ok, Enum.reverse(done)}
      error -> error
    end
  end

  defp local(zip, %{name: name, offset: offset} = entry) do
    case zip do
      <<_::binary-size(^offset), 0x50, 0x4B, 0x03, 0x04, _::binary-size(22), name_size::little-16,
        extra_size::little-16, local::binary-size(name_size), _::binary-size(extra_size),
        _::binary>> ->
        start = offset + 30 + name_size + extra_size

        cond do
          local != name ->
            {:error, "#{name} is named #{local} inside the zip: the zip is not one package."}

          (entry.flags &&& 1) == 1 ->
            {:error, "#{name} is encrypted."}

          entry.method not in [0, 8] or entry.packed == 0xFFFFFFFF or
            entry.size == 0xFFFFFFFF or start + entry.packed > byte_size(zip) ->
            {:error, "The zip could not be unpacked."}

          true ->
            {:ok, Map.put(entry, :start, start)}
        end

      _ ->
        {:error, "The zip could not be unpacked."}
    end
  end

  # Inflates each entry to its file a chunk at a time, stopping once the files pass
  # `budget` whatever the zip declares, and checks each against its size and checksum.
  # Each name was refused before this if it could leave `into` (`inside/1`, `located/2`)
  # or is a link (`refuse_links/1`).
  # sobelow_skip ["Traversal.FileModule"]
  defp write(zip, entries, into, budget) do
    Enum.reduce_while(entries, {:ok, budget}, fn entry, {:ok, left} ->
      if String.ends_with?(entry.name, "/") do
        {:cont, {:ok, left}}
      else
        path = Path.join(into, entry.name)
        File.mkdir_p!(Path.dirname(path))
        data = binary_part(zip, entry.start, entry.packed)

        case File.open!(path, [:write, :binary], &inflate(&1, entry, data, left)) do
          {:ok, left} -> {:cont, {:ok, left}}
          error -> {:halt, error}
        end
      end
    end)
    |> case do
      {:ok, _left} -> :ok
      {:error, :too_big} -> too_much(budget)
      {:error, :corrupt} -> {:error, "The zip could not be unpacked."}
    end
  end

  defp inflate(file, %{method: 0} = entry, data, left) do
    with {:ok, left, crc, size} <- take(file, data, left, :erlang.crc32(<<>>), 0),
         do: done(entry, left, crc, size)
  end

  defp inflate(file, %{method: 8} = entry, data, left) do
    z = :zlib.open()

    try do
      :zlib.inflateInit(z, -15)
      pump(z, file, entry, :zlib.safeInflate(z, data), left, :erlang.crc32(<<>>), 0)
    rescue
      ErlangError -> {:error, :corrupt}
    after
      :zlib.close(z)
    end
  end

  defp pump(z, file, entry, {more, out}, left, crc, size) do
    with {:ok, left, crc, size} <- take(file, IO.iodata_to_binary(out), left, crc, size) do
      case more do
        :continue -> pump(z, file, entry, :zlib.safeInflate(z, []), left, crc, size)
        :finished -> done(entry, left, crc, size)
      end
    end
  end

  defp take(_file, chunk, left, _crc, _size) when byte_size(chunk) > left,
    do: {:error, :too_big}

  defp take(file, chunk, left, crc, size) do
    IO.binwrite(file, chunk)
    {:ok, left - byte_size(chunk), :erlang.crc32(crc, chunk), size + byte_size(chunk)}
  end

  defp done(entry, left, crc, size) do
    if crc == entry.crc and size == entry.size, do: {:ok, left}, else: {:error, :corrupt}
  end

  # What the zip declares it unpacks to; what it really does is bounded as it inflates.
  defp fits(entries, budget) do
    if Enum.sum(Enum.map(entries, & &1.size)) <= budget, do: :ok, else: too_much(budget)
  end

  defp too_much(budget) do
    {:error, "The zip unpacks to more than #{mb(budget)}."}
  end

  defp mb(bytes) when bytes >= 1024 * 1024, do: "#{div(bytes, 1024 * 1024)} MB"
  defp mb(bytes), do: "#{bytes} bytes"

  defp refuse_links(entries) do
    case Enum.find(entries, & &1.link?) do
      nil -> :ok
      %{name: name} -> {:error, "#{name} is a link. A plugin zip holds files only."}
    end
  end

  defp inside(names) do
    case Enum.find(names, &escapes?/1) do
      nil -> :ok
      name -> {:error, "#{name} lies outside the package's folder."}
    end
  end

  defp escapes?(name) do
    String.contains?(name, ["\\", <<0>>]) or String.starts_with?(name, "/") or
      Regex.match?(~r/^[a-zA-Z]:/, name) or ".." in String.split(name, "/")
  end

  defp one_folder(names) do
    kept = Enum.filter(names, &kept?/1)

    case Enum.find(
           kept,
           &(not String.contains?(String.trim_trailing(&1, "/"), "/") and
               not String.ends_with?(&1, "/"))
         ) do
      nil ->
        case kept |> Enum.map(&hd(String.split(&1, "/"))) |> Enum.uniq() do
          [folder] ->
            {:ok, folder}

          [] ->
            {:error, "The zip is empty."}

          many ->
            {:error, "The zip holds #{Enum.join(Enum.sort(many), ", ")}: one package per zip."}
        end

      file ->
        {:error, "#{file} lies outside the package's folder."}
    end
  end

  defp has_manifest(names, folder) do
    if "#{folder}/plugin.json" in names,
      do: :ok,
      else: {:error, "#{folder} has no plugin.json."}
  end

  defp kept?(name), do: hd(String.split(name, "/")) != @ignored
end

defmodule HalC2.Plugins.Zip do
  @moduledoc """
  A plugin package as a zip (`plugins.install`): one folder named for the package's
  id, holding its `plugin.json` and the package's files.

  `unpack/2` refuses a zip that is not exactly that before anything reaches the
  plugins directory: an entry outside the folder (`../`, an absolute path, a file
  beside the folder), a link, a second folder, no `plugin.json`, or a manifest
  `HalC2.Plugins.Package.read/1` refuses. `download/1` fetches one from an address.
  """

  import Bitwise

  alias HalC2.Plugins.Package

  # As much as an upload may be (`HalC2.Attachments`), and what it may unpack to.
  @max_zip_bytes 50 * 1024 * 1024
  @max_unpacked_bytes 200 * 1024 * 1024
  # What macOS adds to the zips it makes, beside the folder.
  @ignored "__MACOSX"

  @doc """
  Unpacks the package in `zip` under `into` (which must not exist yet) and checks
  it: `{:ok, dir}` with `dir` the package's folder, named for its id, or
  `{:error, message}` saying why it is not one package.
  """
  def unpack(zip, into) when is_binary(zip) do
    with {:ok, sizes} <- list(zip),
         :ok <- fits(sizes),
         {:ok, linked} <- links(zip),
         :ok <- refuse_links(linked),
         names = Enum.map(sizes, &elem(&1, 0)),
         :ok <- inside(names),
         {:ok, folder} <- one_folder(names),
         :ok <- has_manifest(names, folder),
         {:ok, files} <- extract(zip) do
      for {name, content} <- files, not String.ends_with?(name, "/"), kept?(name) do
        path = Path.join(into, name)
        File.mkdir_p!(Path.dirname(path))
        File.write!(path, content)
      end

      dir = Path.join(into, folder)

      case Package.read(dir) do
        {:ok, _manifest, _sources, _hash} -> {:ok, dir}
        {:error, message, _hash} -> {:error, message}
      end
    end
  end

  @doc """
  The zip at `url`: over https, or plain http to this machine only. A body larger than
  an upload may be is refused.
  """
  def download(url) when is_binary(url) do
    uri = URI.parse(url)

    if uri.scheme == "https" or (uri.scheme == "http" and uri.host in ["127.0.0.1", "localhost"]) do
      case :httpc.request(:get, {to_charlist(url), [{~c"user-agent", ~c"hal-c2"}]}, http(),
             body_format: :binary
           ) do
        {:ok, {{_, 200, _}, _, body}} when byte_size(body) <= @max_zip_bytes -> {:ok, body}
        {:ok, {{_, 200, _}, _, _}} -> {:error, "#{url} serves more than a plugin zip may be."}
        {:ok, {{_, status, _}, _, _}} -> {:error, "#{url} answered #{status}."}
        {:error, reason} -> {:error, "#{url} could not be reached: #{inspect(reason)}"}
      end
    else
      {:error, "A plugin is downloaded over https."}
    end
  end

  defp http do
    [
      timeout: 120_000,
      connect_timeout: 15_000,
      autoredirect: true,
      ssl: [
        verify: :verify_peer,
        cacerts: :public_key.cacerts_get(),
        depth: 4,
        customize_hostname_check: [match_fun: :public_key.pkix_verify_hostname_match_fun(:https)]
      ]
    ]
  end

  defp list(zip) do
    case :zip.list_dir(zip) do
      {:ok, entries} ->
        {:ok,
         for({:zip_file, name, info, _, _, _} <- entries, do: {to_string(name), elem(info, 1)})}

      {:error, _} ->
        {:error, "The file is not a zip."}
    end
  end

  defp fits(sizes) do
    if Enum.sum(Enum.map(sizes, &elem(&1, 1))) <= @max_unpacked_bytes,
      do: :ok,
      else: {:error, "The zip unpacks to more than #{div(@max_unpacked_bytes, 1024 * 1024)} MB."}
  end

  defp extract(zip) do
    case :zip.extract(zip, [:memory]) do
      {:ok, files} -> {:ok, for({name, content} <- files, do: {to_string(name), content})}
      {:error, _} -> {:error, "The zip could not be unpacked."}
    end
  end

  defp refuse_links([]), do: :ok
  defp refuse_links([name | _]), do: {:error, "#{name} is a link. A plugin zip holds files only."}

  defp inside(names) do
    case Enum.find(names, &escapes?/1) do
      nil -> :ok
      name -> {:error, "#{name} lies outside the package's folder."}
    end
  end

  defp escapes?(name) do
    String.contains?(name, "\\") or String.starts_with?(name, "/") or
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

  # The entries a Unix zip marks as symbolic links, from its central directory:
  # `:zip` reads only the permission bits of an entry's mode, so it lists a link as a
  # file.
  defp links(zip) do
    with [_ | _] = found <- :binary.matches(zip, <<0x50, 0x4B, 0x05, 0x06>>),
         {at, _} = List.last(found),
         <<_::binary-size(^at), _::binary-size(10), count::little-16, _::little-32,
           offset::little-32, _::binary>> <- zip,
         true <- offset <= byte_size(zip),
         {:ok, linked} <- links(binary_part(zip, offset, byte_size(zip) - offset), count, []) do
      {:ok, linked}
    else
      _ -> {:error, "The zip's directory could not be read."}
    end
  end

  defp links(_rest, 0, linked), do: {:ok, linked}

  defp links(
         <<0x50, 0x4B, 0x01, 0x02, made::little-16, _::binary-size(22), name_size::little-16,
           extra_size::little-16, comment_size::little-16, _::binary-size(4), external::little-32,
           _::binary-size(4), name::binary-size(name_size), _::binary-size(extra_size),
           _::binary-size(comment_size), rest::binary>>,
         count,
         linked
       ) do
    link? = made >>> 8 == 3 and (external >>> 16 &&& 0o170000) == 0o120000
    links(rest, count - 1, if(link?, do: [name | linked], else: linked))
  end

  defp links(_rest, _count, _linked), do: :error
end

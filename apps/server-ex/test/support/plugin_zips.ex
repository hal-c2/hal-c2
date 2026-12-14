defmodule HalC2.Test.PluginZips do
  @moduledoc """
  Zips of plugin packages for tests (`HalC2.Plugins.Zip`), made in memory with `:zip`.
  `links` are entries marked as Unix symbolic links, as `zip --symlinks` makes them:
  the entry holds the link's target, and its mode in the central directory says it is
  a link.
  """

  import Bitwise

  @doc "A zip of `files` (`%{name => content}`), with `links` (`%{name => target}`)."
  def zip(files, links \\ %{}) do
    entries =
      for {name, content} <- Enum.sort(Map.merge(files, links)),
          do: {to_charlist(name), content}

    {:ok, {_, zip}} = :zip.create(~c"plugin.zip", entries, [:memory])
    Enum.reduce(Map.keys(links), zip, &mark_link(&2, &1))
  end

  @doc "`files` (`%{path => content}`) named under the folder `folder`, for `zip/2`."
  def files_under(folder, files), do: Map.new(files, fn {path, c} -> {"#{folder}/#{path}", c} end)

  @doc "The files of the package directory `dir`, named under its folder, for `zip/2`."
  def files(dir) do
    folder = Path.basename(dir)

    for path <- Path.wildcard(Path.join(dir, "**"), match_dot: true),
        File.regular?(path),
        into: %{},
        do: {Path.join(folder, Path.relative_to(path, dir)), File.read!(path)}
  end

  @doc """
  `zip` with the entry `name` declaring it unpacks to `size` bytes, in its local header
  and the central directory, whatever its data inflates to: a zip bomb's lie.
  """
  def declare_size(zip, name, size) do
    zip
    |> :binary.matches(name)
    |> Enum.reduce(zip, fn {at, _}, zip ->
      cond do
        at >= 30 and binary_part(zip, at - 30, 4) == <<0x50, 0x4B, 0x03, 0x04>> ->
          put_size(zip, at - 30 + 22, size)

        at >= 46 and binary_part(zip, at - 46, 4) == <<0x50, 0x4B, 0x01, 0x02>> ->
          put_size(zip, at - 46 + 24, size)

        true ->
          zip
      end
    end)
  end

  defp put_size(zip, at, size) do
    <<before::binary-size(^at), _::little-32, rest::binary>> = zip
    before <> <<size::little-32>> <> rest
  end

  # Unix made it, and its mode says symbolic link.
  defp mark_link(zip, name) do
    header = <<0x50, 0x4B, 0x01, 0x02>>

    {at, _} =
      zip
      |> :binary.matches(header)
      |> Enum.map(fn {at, _} = found -> {found, entry_name(zip, at)} end)
      |> Enum.find(fn {_, entry} -> entry == name end)
      |> elem(0)

    <<before::binary-size(^at), sig::binary-size(4), _made::little-16, mid::binary-size(32),
      _external::little-32, rest::binary>> = zip

    before <>
      sig <> <<3 <<< 8 ||| 20::little-16>> <> mid <> <<0o120777 <<< 16::little-32>> <> rest
  end

  defp entry_name(zip, at) do
    <<_::binary-size(^at), _::binary-size(28), size::little-16, _::binary-size(16),
      name::binary-size(size), _::binary>> = zip

    name
  end
end

defmodule HalC2.Test.TmpDir do
  @moduledoc """
  Keeps `System.tmp_dir!()` short enough for Exile's Unix domain sockets during tests
  (`mix test`, `mix features`, `mix prop`, hal-c2/hal-c2#2091).

  `Exile.Process.Exec` binds a Unix socket at `Path.join(System.tmp_dir!(), <16 bytes>)`.
  When an outer environment sets a long `TMPDIR`, that socket path exceeds
  `sockaddr_un.sun_path` (108 bytes on Linux, 104 on macOS) and every Exile spawn fails
  during `bind`. When `System.tmp_dir!()` would push Exile past that limit, this points
  `TMPDIR` at a short per-run directory and removes it when the VM exits.
  """

  # Exile appends "/" plus a 16-byte random token to `System.tmp_dir!()`.
  @socket_suffix_bytes 17
  # Fits inside sockaddr_un.sun_path on both Linux (108 bytes) and macOS (104 bytes),
  # leaving room for the trailing NUL byte.
  @max_socket_path 100
  @max_dir_bytes @max_socket_path - @socket_suffix_bytes

  @doc "Maximum byte length of `TMPDIR` that still leaves room for Exile's Unix socket."
  def max_dir_bytes, do: @max_dir_bytes

  @doc """
  Ensures `System.tmp_dir!()` is short enough for Exile's Unix socket path.

  Returns `:ok` when the current temp directory already fits (or on non-Unix hosts),
  `{:fallback, dir}` when a short per-run directory was created and installed as
  `TMPDIR`, or raises explaining why no short fallback directory could be created.
  """
  def ensure_short!(opts \\ []) do
    os_type = Keyword.get(opts, :os_type, :os.type())

    case os_type do
      {:unix, _} ->
        current = Keyword.get_lazy(opts, :current, &System.tmp_dir!/0) |> normalize()

        if byte_size(current) <= @max_dir_bytes do
          :ok
        else
          bases = Keyword.get_lazy(opts, :bases, &default_bases/0)
          put_env = Keyword.get(opts, :put_env, &System.put_env/2)
          cleanup? = Keyword.get(opts, :cleanup, true)

          case pick_fallback(bases) do
            {:ok, dir} ->
              put_env.("TMPDIR", dir)
              if cleanup?, do: System.at_exit(fn _ -> File.rm_rf(dir) end)
              {:fallback, dir}

            {:error, tried} ->
              reasons =
                case tried do
                  [] -> "none"
                  list -> Enum.map_join(list, "; ", fn {base, reason} -> "#{base}: #{reason}" end)
                end

              raise """
              TMPDIR is too long for Exile Unix domain sockets (#{byte_size(current)} bytes, \
              socket path #{byte_size(current) + @socket_suffix_bytes} bytes > #{@max_socket_path} byte limit): \
              #{current}
              Could not create a short fallback directory (tried: #{reasons}).
              Set TMPDIR to a directory path of at most #{@max_dir_bytes} bytes and re-run.
              """
          end
        end

      _ ->
        :ok
    end
  end

  defp default_bases do
    [System.get_env("XDG_RUNTIME_DIR"), "/tmp"]
    |> Enum.filter(&(is_binary(&1) and &1 != ""))
    |> Enum.map(&normalize/1)
    |> Enum.uniq()
  end

  defp pick_fallback(bases) do
    Enum.reduce_while(bases, {:error, []}, fn base, {:error, tried} ->
      base = normalize(base)

      case try_base(base) do
        {:ok, dir} -> {:halt, {:ok, dir}}
        {:error, reason} -> {:cont, {:error, tried ++ [{base, reason}]}}
      end
    end)
  end

  defp try_base(base) do
    dir = Path.join(base, "hc2t-#{System.pid()}-#{System.unique_integer([:positive])}")

    cond do
      not File.dir?(base) ->
        {:error, "not a directory"}

      byte_size(dir) > @max_dir_bytes ->
        {:error, "path too long (#{byte_size(dir)} bytes > #{@max_dir_bytes})"}

      true ->
        with :ok <- File.mkdir(dir),
             :ok <- File.chmod(dir, 0o700) do
          {:ok, dir}
        else
          {:error, reason} ->
            _ = File.rm_rf(dir)
            {:error, inspect(reason)}
        end
    end
  end

  defp normalize("/"), do: "/"
  defp normalize(path), do: String.trim_trailing(path, "/")
end

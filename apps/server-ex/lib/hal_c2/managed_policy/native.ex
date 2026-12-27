defmodule HalC2.ManagedPolicy.Native do
  @moduledoc """
  The policy a device management tool deployed through the system itself, as JSON text: a
  configuration profile for `io.github.halc2` on macOS, whose keys are the policy's own, or
  the registry value `Policy` of `HKLM\\SOFTWARE\\Policies\\HAL-C2` on Windows, holding the
  policy as one text. Linux has no such store.
  """

  @profile "/Library/Managed Preferences/io.github.halc2.plist"
  @registry "HKLM\\SOFTWARE\\Policies\\HAL-C2"

  @doc """
  `{:ok, source, json}`, `:none` when nothing is deployed, or `{:error, source, reason}`
  when that cannot be told: the MC must not start as if there were no policy.
  """
  @spec read({atom, atom}) ::
          :none | {:ok, String.t(), String.t()} | {:error, String.t(), String.t()}
  def read({:unix, :darwin}) do
    case File.stat(@profile) do
      {:error, :enoent} -> :none
      _ -> plist(@profile)
    end
  end

  def read({:win32, _}), do: registry()
  def read(_os), do: :none

  defp plist(path) do
    case System.cmd("/usr/bin/plutil", ["-convert", "json", "-o", "-", path],
           stderr_to_stdout: true
         ) do
      {json, 0} -> profile(path, JSON.decode(json))
      {output, _} -> {:error, path, "plutil could not read it (#{String.trim(output)})"}
    end
  rescue
    error in ErlangError -> {:error, path, "plutil could not run (#{inspect(error.original)})"}
  end

  @doc """
  `read/1`'s answer for a profile's settings: those of the policy, without the keys the
  system and the tool that deployed it add.
  """
  def profile(path, {:ok, %{} = settings}),
    do: {:ok, path, settings |> own() |> forced() |> own() |> JSON.encode!()}

  def profile(path, _), do: {:error, path, "it is not a set of settings"}

  defp own(settings),
    do: Map.reject(settings, fn {key, _} -> String.starts_with?(key, ["Payload", "_"]) end)

  # Some tools deploy settings wrapped as the older "custom settings" payload.
  defp forced(%{"Forced" => [%{"mcx_preference_settings" => %{} = settings} = entry]} = all)
       when map_size(all) == 1 and map_size(entry) == 1,
       do: settings

  defp forced(settings), do: settings

  defp registry do
    with {:ok, handle} <- :win32reg.open([:read]) do
      try do
        with :ok <- :win32reg.change_key(handle, ~c"\\hklm\\SOFTWARE\\Policies\\HAL-C2"),
             do: :win32reg.value(handle, ~c"Policy")
      after
        :win32reg.close(handle)
      end
    end
    |> case do
      {:ok, text} when is_list(text) -> {:ok, @registry, List.to_string(text)}
      {:ok, _} -> {:error, @registry, "the value Policy must be a text (REG_SZ)"}
      {:error, :enoent} -> :none
      {:error, reason} -> {:error, @registry, "it could not be read (#{reason})"}
    end
  end
end

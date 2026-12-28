defmodule HalC2.Devices.Listing do
  @moduledoc """
  One listing of this machine's simulators and emulators, which can be partial. The device
  hub lists the iOS Simulators and the connected Android devices, and the Android SDK the
  virtual devices that are not running; each of the three can fail while the others answer.

  A listing says which platforms may be incomplete and why, and the devices known from the
  part that failed stay listed (`keep_known/3`) until it answers again: a listing that failed
  says nothing about whether a device is still there.
  """

  alias HalC2.OneLine

  # How much of one warning clients are shown, in characters.
  @warning_length 2_000

  @doc """
  The listing of `hub`, the hub's answer or `{:failed, why}`, and `avds`, the names of the
  virtual devices or `{:failed, why}`, on a machine that can run `platforms`:
  `{devices, missing}`. Each device is `%{"id", "platform", "name", …}` as the hub gives it.
  `missing` is what `keep_known/3` and `incomplete/1` take, `nil` when nothing is.
  """
  def read(hub, avds, platforms) do
    {found, hub_warnings} = from_hub(hub, platforms)
    {names, avd_warnings} = from_sdk(avds)

    stopped =
      for name <- names,
          not Enum.any?(found, &(&1["platform"] == "android" and &1["name"] == name)),
          do: %{"id" => name, "name" => name, "platform" => "android"}

    {found ++ stopped, missing(hub_warnings ++ avd_warnings, platforms)}
  end

  defp from_hub({:failed, why}, platforms), do: {[], [{platforms, why}]}

  defp from_hub(list, platforms) do
    warnings =
      for error <- list["errors"] || [], is_map(error) do
        {error_platforms(error["message"], platforms), warning(error)}
      end

    {(list["simulators"] || []) ++ (list["emulators"] || []), warnings}
  end

  defp from_sdk({:failed, why}), do: {[], [{["avds"], why}]}
  defp from_sdk(names), do: {names, []}

  defp missing([], _platforms), do: nil

  defp missing(warnings, platforms) do
    parts = warnings |> Enum.flat_map(&elem(&1, 0)) |> Enum.uniq()

    %{
      parts: parts,
      platforms: Enum.filter(platforms, &(&1 in parts or (&1 == "android" and "avds" in parts))),
      detail: Enum.map_join(warnings, "\n", &elem(&1, 1))
    }
  end

  # The hub's message starts with the tool that failed.
  defp error_platforms("[apple-utils]" <> _, _platforms), do: ["ios"]
  defp error_platforms("[android-utils]" <> _, _platforms), do: ["android"]
  defp error_platforms(_message, platforms), do: platforms

  @doc """
  What a hub's `%{"message", "error"}` says, on one line: its message, then the cause its
  error gives before the stack trace.
  """
  def warning(error) do
    message = said(error["message"])
    cause = error["error"] |> said() |> before_stack()

    [message, if(not String.contains?(message, cause), do: cause)]
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.join(" ")
    |> HalC2.Redact.text()
    |> OneLine.text(@warning_length)
    |> case do
      "" -> "The device tools reported an error without saying which."
      text -> text
    end
  end

  defp said(text) when is_binary(text), do: String.trim(text)
  defp said(_other), do: ""

  # Each frame of a stack is a line of its own: `    at run (file:///…/index.mjs:1:2)`.
  defp before_stack(text), do: text |> String.split(~r/\r?\n\s+at /, parts: 2) |> hd()

  @doc "The platforms whose devices `missing` may leave out, most often none."
  def incomplete(nil), do: []
  def incomplete(missing), do: missing.platforms

  @doc """
  `devices`, a listing without what `missing` names, with the `known` devices that part gave
  before. A device the listing does have is as the listing says.
  """
  def keep_known(devices, _known, nil), do: devices

  def keep_known(devices, known, missing) do
    listed = MapSet.new(devices, & &1["id"])
    names = for %{"platform" => "android", "name" => name} <- devices, do: name

    kept =
      Enum.filter(known, fn device ->
        part = part(device)

        part in missing.parts and device["id"] not in listed and
          not (part == "avds" and device["name"] in names)
      end)

    # A virtual device last seen running is not also listed as one that is stopped.
    running = for device <- kept, part(device) == "android", do: device["name"]

    devices
    |> Enum.reject(&(part(&1) == "avds" and &1["name"] in running))
    |> Kernel.++(kept)
    |> Enum.sort_by(&(&1["platform"] == "android"))
  end

  # A virtual device that is not running goes by its name; the hub's have a serial, which
  # can be the name of one that runs.
  defp part(%{"platform" => "android", "id" => same, "name" => same} = device),
    do: if(device["booted"] == true, do: "android", else: "avds")

  defp part(%{"platform" => platform}), do: platform
end

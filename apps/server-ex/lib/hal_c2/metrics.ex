defmodule HalC2.Metrics do
  @moduledoc """
  The MC's request and turn metrics, as `:telemetry` events for whoever attaches (an
  exporter plugin, a test). Nothing is kept or sent while nobody does.

    * `[:hal_c2, :request, :stop]`: a client's request ended. Measurements `%{duration:}`
      (native time units); metadata `%{kind: :rpc | :subscription, method:, outcome:}`.
    * `[:hal_c2, :provider, :turn, :stop]`: a provider turn ended. Measurements
      `%{duration:}`; metadata `%{provider:, model_family:, outcome:}`.

  An outcome is `"success"`, `"failure"` or `"interrupt"`, the last for a request stopped
  because the client left or let it go. A model is labelled by its family
  (`model_family/1`), never by name, so the labels stay few.
  """

  @request [:hal_c2, :request, :stop]
  @turn [:hal_c2, :provider, :turn, :stop]

  @doc "A client's RPC answered with `reply`, started at `started_ms` (system time)."
  def rpc(method, reply, started_ms) do
    outcome = if match?({:error, _}, reply), do: "failure", else: "success"
    elapsed = max(System.system_time(:millisecond) - started_ms, 0)
    duration = System.convert_time_unit(elapsed, :millisecond, :native)

    :telemetry.execute(@request, %{duration: duration}, %{
      kind: :rpc,
      method: method,
      outcome: outcome
    })
  end

  @doc """
  A subscription `id` the calling socket opened for `shape`. It is counted once it ends
  (`subscription_ended/2`); its start is kept in the socket's process dictionary, which
  ends with the socket.
  """
  def subscription_started(id, shape),
    do: Process.put({__MODULE__, id}, {System.monotonic_time(), shape_name(shape)})

  @doc "Subscription `id` of the calling socket ended with `outcome`; a no-op for one not open."
  def subscription_ended(id, outcome) do
    case Process.delete({__MODULE__, id}) do
      {started, name} ->
        :telemetry.execute(
          @request,
          %{duration: System.monotonic_time() - started},
          %{kind: :subscription, method: name, outcome: outcome}
        )

      nil ->
        :ok
    end
  end

  @doc "Subscription `id` of the calling socket ended without being counted."
  def subscription_dropped(id) do
    Process.delete({__MODULE__, id})
    :ok
  end

  @doc "The calling socket is closing: every subscription it still has open was interrupted."
  def subscriptions_interrupted do
    for {{__MODULE__, id}, _} <- Process.get(), do: subscription_ended(id, "interrupt")
    :ok
  end

  # The shape's type as the wire names it: `{:resource_telemetry, mc}` is "resourceTelemetry".
  # Two shapes' wire names are not their camelized atoms (see `HalC2.Web.Protocol`).
  defp shape_name({:environment, _environment, %{"type" => type}}), do: type
  defp shape_name(shape) when is_tuple(shape), do: shape |> elem(0) |> shape_name()
  defp shape_name(:openshell), do: "openShell"
  defp shape_name(:plugin_topic), do: "plugin"

  defp shape_name(type) do
    <<first::utf8, rest::binary>> = type |> to_string() |> Macro.camelize()
    String.downcase(<<first::utf8>>) <> rest
  end

  @doc """
  A provider turn ended with `status` (`"completed"`, `"failed"`, `"interrupted"`, `"cancelled"`),
  started at `started_ms` (system time).
  """
  def turn(provider, model, status, started_ms) do
    outcome =
      case status do
        "completed" -> "success"
        status when status in ["interrupted", "cancelled"] -> "interrupt"
        _ -> "failure"
      end

    elapsed = max(System.system_time(:millisecond) - started_ms, 0)

    :telemetry.execute(
      @turn,
      %{duration: System.convert_time_unit(elapsed, :millisecond, :native)},
      %{provider: provider, model_family: model_family(model), outcome: outcome}
    )
  end

  @doc """
  The family a model's metrics are labelled with: `gpt`, `claude`, `gemini` or `other`,
  matched case-insensitively anywhere in the name; nil for no model.
  """
  def model_family(model) when is_binary(model) do
    case model |> String.trim() |> String.downcase() do
      "" -> nil
      name -> Enum.find(~w(gpt claude gemini), "other", &String.contains?(name, &1))
    end
  end

  def model_family(_model), do: nil
end

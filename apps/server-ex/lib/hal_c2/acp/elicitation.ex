defmodule HalC2.Acp.Elicitation do
  @moduledoc """
  An ACP agent's request for input under each name agents know it by: the protocol's
  `elicitation/create`, and the names it had before. What HAL-C2 cannot serve is refused
  with a protocol error, and the user is asked nothing.
  """

  @requests ["elicitation/create", "session/elicitation", "_session/elicitation"]
  @ends ["elicitation/complete", "session/elicitation/complete"]

  @doc "Whether `method` asks the user for input."
  defguard is_request(method) when method in @requests

  @doc "Whether `method` says that a request for input is over."
  defguard is_end(method) when method in @ends

  @doc "Whether a request says what it asks for, in a mode HAL-C2 knows."
  @spec valid?(term) :: boolean
  def valid?(%{"message" => message}) when not (is_binary(message) or is_nil(message)), do: false

  def valid?(%{"mode" => "url"} = params),
    do: is_binary(params["url"]) and is_binary(params["elicitationId"])

  def valid?(%{"mode" => "form"} = params), do: is_map(params["requestedSchema"])
  def valid?(%{"mode" => mode}), do: is_binary(mode)
  def valid?(_params), do: false

  @doc "The answer to a request that is not `valid?/1`, by the `method` it came under."
  @spec invalid(String.t()) :: {:error, map}
  def invalid(method) do
    message = "Invalid payload for ACP extension method '#{method}'."
    {:error, %{"code" => -32602, "message" => message}}
  end

  @doc "The answer where nothing can ask the user: in a sandboxed review or text generation."
  @spec unserved(String.t()) :: {:error, map}
  def unserved(method),
    do: {:error, %{"code" => -32601, "message" => "Method not found: #{method}"}}
end

defmodule HalC2.Acp.Kiro do
  @moduledoc """
  How Kiro compacts a conversation. It answers a `/compact` prompt as chat, so the thread
  runtime sends Kiro's own request (`compact_method/0`) for a bare `/compact`, and refuses
  one to a Kiro that did not say it has it (`compacts?/1`, upstream #35866).

  Kiro names itself nowhere but in its extensions (`_meta.kiro` of its capabilities), which
  an older one may lack: the registry agent's id tells then.
  """

  @compact "_kiro/session/compact"

  @spec compact_method() :: String.t()
  def compact_method, do: @compact

  @doc "Whether the registry agent `agent_id`, which answered with `capabilities`, is Kiro."
  @spec agent?(String.t() | nil, map | nil) :: boolean
  def agent?(agent_id, capabilities) do
    is_map(extensions(capabilities)) or
      (is_binary(agent_id) and agent_id =~ ~r/\Akiro(-|\z)/)
  end

  @doc "Whether Kiro, by its `capabilities`, has a request that compacts a session."
  @spec compacts?(map | nil) :: boolean
  def compacts?(capabilities) do
    case extensions(capabilities) do
      %{"extensionMethods" => methods} when is_list(methods) -> @compact in methods
      _ -> false
    end
  end

  @doc "Kiro's answer to that request, as the answer to a prompt ends a turn."
  @spec answer({:ok, term} | {:error, term}) :: {:ok, map} | {:error, term}
  def answer({:ok, %{"success" => true}}), do: {:ok, %{"stopReason" => "end_turn"}}

  def answer({:ok, _refused}),
    do: {:error, %{"message" => "Kiro could not compact the conversation."}}

  def answer(error), do: error

  defp extensions(%{"_meta" => %{"kiro" => kiro}}), do: kiro
  defp extensions(_capabilities), do: nil
end

Code.require_file("../../../../plugins/dictation/mc/dictation.ex", __DIR__)

defmodule HalC2.DictationPropTest do
  @moduledoc """
  The laws of the dictation plugin's pure answers (`HalC2Plugins.Dictation`):
  whatever settings and recording it is handed — the wire and a settings
  document the user may have edited by hand — it answers, never raises, and
  a recording it cannot transcribe is an error in words. Transcribing with
  a real program is covered by `features/plugins/dictation.feature`.
  """

  use ExUnit.Case, async: true
  use PropCheck

  alias HalC2Plugins.Dictation

  defp junk, do: oneof([nil, false, true, 0, 1.5, "", "x", [], ["a", 1], %{}, %{"k" => 1}])

  defp settings do
    let(
      entries <-
        list({elements(~w(program arguments language localProgram localArguments other)), junk()}),
      do: Map.new(entries)
    )
  end

  defp recording do
    let(
      entries <- list({elements(~w(audio format language other)), junk()}),
      do: Map.new(entries)
    )
  end

  property "transcribe answers an error in words or a transcript, never raises" do
    forall {settings, recording} <- {settings(), recording()} do
      case Dictation.transcribe(recording, settings) do
        {:ok, %{"text" => text}} -> is_binary(text)
        {:error, message} -> is_binary(message) and message != ""
        _other -> false
      end
    end
  end

  property "with no program named, every recording is refused for want of one" do
    forall {settings, recording} <- {settings(), recording()} do
      settings = Map.delete(settings, "program")

      Dictation.transcribe(recording, settings) ==
        {:error, "Dictation on this machine has no transcription program configured."}
    end
  end

  property "validate_settings answers :ok or an error in words, never raises" do
    forall settings <- settings() do
      case Dictation.validate_settings(settings) do
        :ok -> true
        {:error, message} -> is_binary(message) and message != ""
        _other -> false
      end
    end
  end

  property "capabilities always name streaming false and a list of languages" do
    forall settings <- settings() do
      %{"languages" => languages, "streaming" => false, "maxSeconds" => seconds} =
        Dictation.speech_capabilities(settings)

      is_list(languages) and Enum.all?(languages, &is_binary/1) and seconds == 300
    end
  end
end

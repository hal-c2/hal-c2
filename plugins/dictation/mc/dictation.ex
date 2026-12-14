defmodule HalC2Plugins.Dictation do
  @moduledoc """
  Dictation as a bundled plugin: this machine as a speech backend
  (`HalC2.Plugins.SpeechBackend`) and the composer's microphone on each
  device (the `composer.actions` slot, `ui/DictationButton.ljos`).

  As a backend, it runs the transcription program the settings name with a
  recording's file as its last argument and takes what it prints as the
  transcript. The recording is written to a file in the plugin's data
  folder only for the run and deleted with it, whatever happens; nothing
  else of a recording is kept. Without a program it transcribes nothing
  and says so to whoever sent the recording.

  The composer's microphone runs a recording helper on the device itself
  (the desktop's and phone's `LocalTranscriber`); `call("localConfig", ...)`
  hands the button the helper the settings name for devices. The button
  puts the transcript in the draft through the composer's own slot data
  and never sends it.

  `config :hal_c2, :dictation, timeout_ms: ms` bounds one transcription,
  as the tests shorten it.
  """
  # Two kinds: the shared callbacks once, then each kind's own
  # (`HalC2.Plugins.Kind`).
  @behaviour HalC2.Plugins.Kind
  @behaviour HalC2.Plugins.SpeechBackend.Own
  @behaviour HalC2.Plugins.Extension.Own

  alias HalC2.Plugins.Host

  @id "dictation"
  # Five minutes of speech is the longest recording dictation makes
  # (features/mobile/voice-input.feature); a finished recording well past
  # that is refused rather than written to disk.
  @max_audio_bytes 25 * 1024 * 1024
  @max_seconds 300

  # --- speech backend ---------------------------------------------------

  @impl HalC2.Plugins.SpeechBackend.Own
  def speech_capabilities(settings) do
    %{
      "languages" => languages(settings),
      "streaming" => false,
      "maxSeconds" => @max_seconds
    }
  end

  @impl HalC2.Plugins.SpeechBackend.Own
  def transcribe(recording, settings) do
    with {:ok, program} <- program(settings),
         {:ok, audio} <- audio(recording),
         {:ok, text} <- run(program, arguments(settings, recording), audio, recording) do
      {:ok, transcript(text, recording, settings)}
    end
  end

  defp transcript(text, recording, settings) do
    %{"text" => String.trim(text)}
    |> then(fn out ->
      case language_tag(recording["language"]) || language_tag(language(settings)) do
        tag when is_binary(tag) -> Map.put(out, "language", tag)
        _ -> out
      end
    end)
  end

  defp run(program, arguments, audio, recording) do
    dir = Host.data_dir(@id)

    path =
      Path.join(dir, "recording-#{System.unique_integer([:positive])}.#{extension(recording)}")

    try do
      with :ok <- File.write(path, audio),
           {:ok, out} <- timed(program, arguments ++ [path]) do
        if String.trim(out) == "",
          do: {:error, "The transcription program returned no speech."},
          else: {:ok, out}
      end
    after
      File.rm(path)
    end
  end

  # The exec failure is rescued inside the task and returned as a tagged
  # result: the task is linked, so a raise in it would take the caller down
  # by link before Task.yield could answer, and never reach an error return.
  defp timed(program, arguments) do
    task =
      Task.async(fn ->
        try do
          {:ran, System.cmd(program, arguments, stderr_to_stdout: false)}
        rescue
          e in ErlangError -> {:could_not_run, Exception.message(e)}
        end
      end)

    case Task.yield(task, timeout_ms()) || Task.shutdown(task, :brutal_kill) do
      {:ok, {:ran, {out, 0}}} ->
        {:ok, out}

      {:ok, {:ran, {out, status}}} ->
        {:error, failure(program, out, status)}

      {:ok, {:could_not_run, message}} ->
        {:error, "The transcription program could not run: #{message}"}

      {:exit, reason} ->
        {:error, "The transcription program failed: #{inspect(reason)}"}

      nil ->
        {:error, "The transcription program did not finish in time."}
    end
  end

  defp failure(program, out, status) do
    detail = out |> String.trim() |> String.slice(-200, 200)
    base = "The transcription program #{Path.basename(program)} exited with #{status}."
    if detail == "", do: base, else: "#{base} #{detail}"
  end

  defp timeout_ms,
    do: :hal_c2 |> Application.get_env(:dictation, []) |> Keyword.get(:timeout_ms, 120_000)

  # --- the composer's button --------------------------------------------

  @impl HalC2.Plugins.Extension.Own
  def call("localConfig", _input, %{settings: settings}) do
    {:ok,
     %{
       "program" => setting(settings, "localProgram"),
       "arguments" => setting_list(settings, "localArguments")
     }}
  end

  def call(method, _input, _context), do: {:error, "Dictation has no #{method} call."}

  # --- settings -----------------------------------------------------------

  @impl HalC2.Plugins.Kind
  def validate_settings(settings) do
    Enum.find_value(
      [{"program", "Transcription program"}, {"localProgram", "Recording helper"}],
      fn
        {key, label} ->
          case setting(settings, key) do
            "" ->
              nil

            path ->
              if executable?(path),
                do: nil,
                else: {:error, "#{label} #{path} is not a program this machine can run."}
          end
      end
    ) || validate_language(settings)
  end

  defp validate_language(settings) do
    case setting(settings, "language") do
      "" ->
        :ok

      tag ->
        if language_tag(tag),
          do: :ok,
          else: {:error, "Language #{tag} is not a language tag such as en or de-DE."}
    end
  end

  defp program(settings) do
    case setting(settings, "program") do
      "" ->
        {:error, "Dictation on this machine has no transcription program configured."}

      path ->
        if executable?(path),
          do: {:ok, path},
          else:
            {:error, "The transcription program #{path} is not a program this machine can run."}
    end
  end

  defp executable?(path) when is_binary(path) do
    with true <- Path.type(path) == :absolute,
         {:ok, %{type: :regular, mode: mode}} <- File.stat(path) do
      Bitwise.band(mode, 0o111) != 0
    else
      _ -> false
    end
  end

  defp audio(%{"audio" => encoded}) when is_binary(encoded) do
    with {:ok, audio} <- Base.decode64(encoded),
         true <- byte_size(audio) <= @max_audio_bytes do
      {:ok, audio}
    else
      :error -> {:error, "The recording is not the base64 audio speech.transcribe takes."}
      false -> {:error, "The recording is longer than dictation takes."}
    end
  end

  defp audio(_recording), do: {:error, "The recording carries no audio."}

  defp extension(%{"format" => format}) when is_binary(format) do
    if format =~ ~r/\A[A-Za-z0-9]{1,8}\z/, do: String.downcase(format), else: "audio"
  end

  defp extension(_recording), do: "audio"

  # Only a language tag is ever substituted into the program's arguments (or
  # named in an answer): the recording's language comes from the client, so
  # anything else is dropped and the settings' language stands instead.
  defp arguments(settings, recording) do
    language = language_tag(recording["language"]) || language_tag(language(settings)) || ""

    Enum.map(setting_list(settings, "arguments"), &String.replace(&1, "{language}", language))
  end

  @language_tag ~r/\A[A-Za-z]{2,3}(-[A-Za-z0-9]{1,8})*\z/

  defp language_tag(tag) when is_binary(tag), do: if(tag =~ @language_tag, do: tag)
  defp language_tag(_tag), do: nil

  defp languages(settings) do
    case language_tag(language(settings)) do
      tag when is_binary(tag) -> [tag]
      _ -> []
    end
  end

  defp language(settings) do
    case setting(settings, "language") do
      "" -> nil
      tag -> tag
    end
  end

  defp setting(settings, key) do
    case settings[key] do
      value when is_binary(value) -> String.trim(value)
      _ -> ""
    end
  end

  defp setting_list(settings, key) do
    case settings[key] do
      list when is_list(list) -> Enum.filter(list, &is_binary/1)
      _ -> []
    end
  end
end

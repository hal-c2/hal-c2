defmodule HalC2.Steps.Plugins.SpeechBackends do
  @moduledoc """
  Steps for `features/plugins/speech-backends.feature` and
  `features/plugins/dictation.feature`: speech backends listed and called
  over the client's socket (`speech.backends`, `speech.transcribe`), the
  parrot fixture as a generic backend, and the real dictation package
  (`plugins/dictation`) copied in as bundled or installed, transcribing
  with a fake program that prints a fixed transcript.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.Steps.Plugins.Fixtures
  alias HalC2.Test.Mc.World

  @audio Base.encode64("pretend audio")

  # --- a generic backend ---------------------------------------------------

  step "the speech backend {string} is running", %{args: [id]} = context do
    Fixtures.probe()
    context = Fixtures.install(context, id)
    Fixtures.enable(context, id)
  end

  # --- asking and sending ----------------------------------------------------

  step "a client asks the environment for its speech backends", context do
    context = Fixtures.ensure(context)
    {result, context} = World.call!(context, "speech.backends", %{})
    Map.put(context, :backends, result["backends"])
  end

  step "a client sends a recording to the backend {string}", %{args: [id]} = context do
    send_recording(context, id, %{})
  end

  step "a client sends a recording in the language {string} to the backend {string}",
       %{args: [language, id]} = context do
    send_recording(context, id, %{"language" => language})
  end

  defp send_recording(context, id, extra) do
    context = Fixtures.ensure(context)
    payload = Map.merge(%{"backend" => id, "audio" => @audio, "format" => "wav"}, extra)
    {reply, context} = World.call(context, "speech.transcribe", payload)
    Map.put(context, :transcribe_reply, reply)
  end

  step "no speech backend is listed", context do
    assert context.backends == []
    context
  end

  step "{string} is listed with the languages {string} and {string}",
       %{args: [id, first, second]} = context do
    assert [%{"id" => ^id, "languages" => [^first, ^second]}] = context.backends
    context
  end

  step "{string} is listed with the language {string}", %{args: [id, language]} = context do
    assert [%{"id" => ^id, "languages" => [^language]}] = context.backends
    context
  end

  step "the client gets the transcript {string}", %{args: [text]} = context do
    assert {:ok, %{"text" => ^text}} = context.transcribe_reply
    context
  end

  step "the client is told the backend is not running", context do
    assert {:error, message, _detail} = context.transcribe_reply
    assert message =~ "not running"
    context
  end

  step "the client is told why: {string}", %{args: [text]} = context do
    assert {:error, message, _detail} = context.transcribe_reply
    assert message =~ text
    context
  end

  step "{string} never saw the recording", %{args: [id]} = context do
    refute_received {:transcribed, ^id, _recording}
    context
  end

  # --- the dictation package -------------------------------------------------

  step "the MC ships the dictation package", context do
    root = Path.join(context.mc.home, "bundled")
    save_bundled_env(context)
    Application.put_env(:hal_c2, :bundled_plugins, [])
    Application.put_env(:hal_c2, :bundled_packages_dir, root)
    Application.put_env(:hal_c2, :bundled_packages, ["dictation"])
    copy_package(Path.join(root, "dictation"))
    context |> Fixtures.ensure() |> Map.put(:bundled_env, true)
  end

  step "dictation is running with a fake transcription program", context do
    context = install_dictation(context)
    program = fake_program(context)
    save = %{"id" => "dictation", "settings" => %{"program" => program}}
    {_, context} = World.call!(context, "plugins.saveSettings", save)
    context
  end

  step "dictation is running with no transcription program", context do
    install_dictation(context)
  end

  step "its language is {string}", %{args: [language]} = context do
    save = %{"id" => "dictation", "settings" => %{"language" => language}}
    {_, context} = World.call!(context, "plugins.saveSettings", save)
    context
  end

  step "no recording is kept in the dictation plugin's data", context do
    dir = Path.join(context.mc.home, "plugin-data/dictation")
    leftovers = dir |> File.ls() |> elem(1) |> Enum.filter(&String.starts_with?(&1, "recording-"))
    assert leftovers == []
    context
  end

  step "the user sets the transcription program to {string}", %{args: [path]} = context do
    save = %{"id" => "dictation", "settings" => %{"program" => path}}
    {reply, context} = World.call(context, "plugins.saveSettings", save)
    Map.put(context, :save_reply, reply)
  end

  step "the save is refused saying it is not a program this machine can run", context do
    assert {:error, message, _detail} = context.save_reply
    assert message =~ "not a program this machine can run"
    context
  end

  defp install_dictation(context) do
    context = Fixtures.ensure(context)
    copy_package(Path.join([context.mc.home, "plugins", "dictation"]))
    context = Fixtures.rescan(context)
    Fixtures.enable(context, "dictation")
  end

  defp copy_package(to) do
    from = Path.expand("../../../../../plugins/dictation", __DIR__)
    File.rm_rf!(to)
    File.mkdir_p!(Path.dirname(to))
    {:ok, _files} = File.cp_r(from, to)
    :ok
  end

  defp fake_program(context) do
    path = Path.join(context.mc.home, "fake-whisper.sh")
    File.write!(path, "#!/bin/sh\necho run the tests\n")
    File.chmod!(path, 0o755)
    path
  end

  defp save_bundled_env(%{bundled_env: true}), do: :ok

  defp save_bundled_env(_context) do
    saved =
      Map.new([:bundled_packages, :bundled_packages_dir, :bundled_plugins], fn key ->
        {key, Application.fetch_env(:hal_c2, key)}
      end)

    ExUnit.Callbacks.on_exit(fn ->
      for {key, value} <- saved do
        case value do
          {:ok, value} -> Application.put_env(:hal_c2, key, value)
          :error -> Application.delete_env(:hal_c2, key)
        end
      end
    end)
  end
end

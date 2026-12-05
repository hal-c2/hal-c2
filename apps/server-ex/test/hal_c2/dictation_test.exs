Code.require_file("../../../../plugins/dictation/mc/dictation.ex", __DIR__)

defmodule HalC2.DictationTest do
  @moduledoc """
  The dictation plugin's speech backend (`plugins/dictation/mc`): a program
  that cannot exec is an error in words and never takes the caller down, and
  only a language tag is substituted into the program's arguments.
  Transcribing end to end through the plugin host is covered by
  `features/plugins/dictation.feature`; the never-raises laws are in
  `prop/hal_c2/dictation_prop_test.exs`.
  """
  use ExUnit.Case, async: true

  alias HalC2Plugins.Dictation

  @audio %{"audio" => Base.encode64("not really audio")}

  defp script!(dir, name, body, mode \\ 0o755) do
    path = Path.join(dir, name)
    File.write!(path, body)
    File.chmod!(path, mode)
    path
  end

  test "the package reads" do
    dir = Path.expand("../../../../plugins/dictation", __DIR__)
    assert {:ok, manifest, sources, _hash} = HalC2.Plugins.Package.read(dir)
    assert manifest.id == "dictation"
    assert Enum.map(sources, &Path.basename/1) == ["dictation.ex"]
  end

  @tag :tmp_dir
  test "a program that cannot exec answers could not run, and the caller lives", %{
    tmp_dir: dir
  } do
    # Passes executable?/1 (absolute, regular, an exec bit set) but cannot
    # be run by this user: only the other-exec bit is set, so the owner's
    # exec check fails and System.cmd raises ErlangError :eacces inside
    # the timed task (as it also does for a program removed after the
    # check). The rescue inside the task turns that raise into this
    # answer; without it the linked task would take this test process
    # down with it, so the second call answering at all is the caller,
    # alive. (As root the exec would go ahead and meet the missing
    # interpreter instead; these tests do not run as root.)
    program =
      script!(dir, "bad-interpreter", "#!/definitely/not/an/interpreter\necho hi\n", 0o001)

    assert {:error, message} = Dictation.transcribe(@audio, %{"program" => program})
    assert message =~ "could not run"

    assert {:error, "Dictation on this machine has no transcription program configured."} =
             Dictation.transcribe(@audio, %{})
  end

  @tag :tmp_dir
  test "only a language tag reaches {language} in the program's arguments", %{tmp_dir: dir} do
    program = script!(dir, "echo-args", "#!/bin/sh\nprintf '%s ' \"$@\"\n")

    settings = %{
      "program" => program,
      "arguments" => ["--language={language}"],
      "language" => "de"
    }

    assert {:ok, %{"text" => text, "language" => "fr-CA"}} =
             Dictation.transcribe(Map.put(@audio, "language", "fr-CA"), settings)

    assert text =~ "--language=fr-CA"

    for bad <- ["--evil", "en; rm -rf /", "not a tag", "e", "english-"] do
      assert {:ok, %{"text" => text, "language" => "de"}} =
               Dictation.transcribe(Map.put(@audio, "language", bad), settings),
             "language #{inspect(bad)} should have been dropped"

      assert text =~ "--language=de"
      refute text =~ "--language=#{bad}"
    end
  end

  test "the settings' language must be a tag, and capabilities name only a tag" do
    assert :ok = Dictation.validate_settings(%{"language" => "de-DE"})
    assert :ok = Dictation.validate_settings(%{"language" => ""})

    assert {:error, message} = Dictation.validate_settings(%{"language" => "not a tag!"})
    assert message =~ "not a language tag"

    assert %{"languages" => ["de"]} = Dictation.speech_capabilities(%{"language" => "de"})
    assert %{"languages" => []} = Dictation.speech_capabilities(%{"language" => "!!"})
  end
end

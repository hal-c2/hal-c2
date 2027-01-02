defmodule HalC2.AntigravityStartTest do
  # What HAL-C2 makes of an Antigravity runtime before and as it starts: which program it
  # runs, the version it knows, and the reason a start failed.
  use ExUnit.Case, async: false

  alias HalC2.Acp.Antigravity
  alias HalC2.Acp.Antigravity.ReleaseInfo
  alias HalC2.Acp.Antigravity.StartFailure
  alias HalC2.Test.Env

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    Env.put_app(:home, dir)
    Env.put_system("HOME", dir)
    :ok
  end

  describe "the reason a start failed" do
    test "names no IPv6, too large pages and a missing SOCKS dependency" do
      for {said, text} <- [
            {"OSError: AF_INET6 is not available", "IPv6 loopback"},
            {"enforce_kernel_ipv6_support failed", "IPv6 loopback"},
            {"page-size.cc:20] Check failed", "4 KiB memory pages"},
            {"python-socks is required to use a SOCKS proxy", "python-socks"}
          ] do
        assert StartFailure.explain(%{"ended" => true, "stderr" => said}) =~ text
      end

      socks = "python-socks is required to use a SOCKS proxy"
      assert text = StartFailure.explain(%{"message" => socks})
      assert text == StartFailure.explain(%{"message" => "x", "data" => %{"details" => socks}})
      assert StartFailure.known?(text)
    end

    test "is not made up, and keeps what the runtime printed to itself" do
      url = "https://accounts.google.com/o/oauth2/auth?state=secret"
      assert StartFailure.explain(%{"ended" => true, "stderr" => url}) == nil
      assert StartFailure.explain(%{"message" => "no", "data" => "text"}) == nil
      assert StartFailure.explain(:timeout) == nil
      said = StartFailure.explain(%{"ended" => true, "stderr" => "AF_INET6 " <> url})
      refute said =~ "secret"
      refute StartFailure.known?(url)
    end

    test "only a known page size over 4 KiB stops an install" do
      assert StartFailure.kernel(4096) == :ok
      assert StartFailure.kernel(nil) == :ok
      assert {:error, _} = StartFailure.kernel(16_384)
    end
  end

  describe "the version a runtime reported" do
    test "stands until the file is replaced, and an answer without one keeps it", %{tmp_dir: dir} do
      exe = runnable(Path.join(dir, "agy"))
      assert ReleaseInfo.version(exe) == nil
      assert ReleaseInfo.record(exe, %{}) == nil
      assert ReleaseInfo.record(exe, said("1.5.1")) == "1.5.1"
      for init <- [%{}, said("unknown"), said("")], do: ReleaseInfo.record(exe, init)
      assert ReleaseInfo.version(exe) == "1.5.1"

      runnable(exe <> ".new")
      File.rename!(exe <> ".new", exe)
      assert ReleaseInfo.version(exe) == nil
    end

    test "decides whether it is told HAL-C2 or a client it knows" do
      for version <- ["1.5.1", "1.10.0", "2.0.0", "agy_acp_server_1.5.1"],
          do: assert(%{"name" => "hal-c2", "version" => _} = ReleaseInfo.client(version))

      for version <- [nil, "unknown", "1.4.5", "1.5.0", "agy_acp_server_1.1.1"],
          do: assert(%{"name" => "zed"} = ReleaseInfo.client(version))
    end

    defp said(version), do: %{"agentInfo" => %{"version" => version}}
  end

  describe "a custom binary path" do
    test "is the agy CLI by its name or the file it links to, under the name given",
         %{tmp_dir: dir} do
      agy = runnable(Path.join(dir, "bin/agy"))
      link = Path.join(dir, "my-agent")
      File.ln_s!(agy, link)

      for path <- [agy, link, "~/bin/agy"] do
        assert {:ok, %{harness: nil, source: "override"} = found} = Antigravity.resolve(path)
        assert found.executable == String.replace(path, "~", dir)
      end
    end

    test "is found by name in the PATH's own folders, as agy.exe on Windows", %{tmp_dir: dir} do
      bin = Path.join(dir, "bin")
      agy = runnable(Path.join(bin, "agy"))
      Env.put_system("PATH", bin)
      assert {:ok, %{executable: ^agy}} = Antigravity.resolve("agy")

      File.rename!(agy, agy <> ".exe")
      assert {:error, _} = Antigravity.resolve("agy")
      Env.put_app(:antigravity_platform, {"win32", "x64"})
      Env.put_app(:os_type, {:win32, :nt})
      exe = agy <> ".exe"
      assert {:ok, %{executable: ^exe}} = Antigravity.resolve("agy")
    end

    test "of another program still needs its helper beside it", %{tmp_dir: dir} do
      other = runnable(Path.join(dir, "other"))
      assert {:error, "The custom Antigravity" <> _} = Antigravity.resolve(other)
      File.write!(Path.join(dir, "agy"), "not runnable")
      assert {:error, _} = Antigravity.resolve(Path.join(dir, "agy"))
    end
  end

  # Upstream #26928.
  test "models listed under one name read apart, and stay saved as the runtime named them" do
    start_supervised!(HalC2.Settings)

    named =
      for {id, name} <- [{"a", "Flash"}, {"b", "Flash"}, {"c", "Pro"}, {"d", "Flash"}],
          do: %{"slug" => id, "name" => name}

    Antigravity.put_account("antigravity", named)

    entry = Antigravity.entry_fields(%{"enabled" => false, "auth" => %{}}, "antigravity")
    shown = for model <- entry["models"], do: model["name"]
    assert shown == ["Flash", "Flash (b)", "Pro", "Flash (d)"]
    # A session's own list is compared with the saved one, so that stays as it was reported.
    assert Antigravity.account("antigravity")["models"] == named
  end

  describe "a skill file" do
    test "costs the search its header only, however long the header or the body",
         %{tmp_dir: dir} do
      header = "---\nname: big\ndescription: #{String.duplicate("d", 5_000)}\n---\n"
      # Nine bodies over the whole search's 8 MB budget between them.
      for n <- 1..9, do: skill(dir, "s#{n}", String.replace(header, "big", "s#{n}"), 950_000)

      assert {:ok, skills} = Antigravity.skills(dir, dir)
      assert Enum.sort(Enum.map(skills, & &1["name"])) == Enum.map(1..9, &"s#{&1}")
      assert Enum.all?(skills, &(String.length(&1["description"]) == 5_000))
    end

    test "with a header over 1 MB stops the search", %{tmp_dir: dir} do
      skill(dir, "endless", "---\nname: endless\n", 1_000_001)
      assert {:error, "Antigravity skill discovery exceeded" <> _} = Antigravity.skills(dir, dir)
    end
  end

  defp skill(dir, name, header, body) do
    path = Path.join([dir, ".agents", "skills", name, "SKILL.md"])
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, header <> String.duplicate("x", body))
  end

  describe "what an instance says of its access before it connected" do
    setup do
      start_supervised!(HalC2.Settings)
      on_exit(fn -> for key <- [:models, :unauthenticated], do: forget(key) end)
    end

    test "names its API key, and a Google account only where one signs in", %{tmp_dir: dir} do
      # As once the runtime was looked at, which asks nothing of the account.
      HalC2.PersistentTerm.put({HalC2.Acp, "antigravity", :models}, [])
      google = access(dir, "oauth-personal", %{})
      assert google["message"] =~ "Google account access is not checked yet"
      assert google["auth"] == %{"status" => "unknown"}

      for {method, label} <- [
            {"gemini-api-key", "Gemini API key"},
            {"agent-platform", "Agent Platform"}
          ] do
        missing = access(dir, method, %{})
        assert missing["message"] =~ "API key"
        assert %{"type" => ^method, "label" => ^label} = missing["auth"]

        unchecked = access(dir, method, %{"apiKey" => "made-up"})
        assert unchecked["message"] =~ "Connect with #{label} to load models."

        HalC2.PersistentTerm.put({HalC2.Acp, "antigravity", :unauthenticated}, true)
        out = access(dir, method, %{"apiKey" => "made-up"})
        assert out["message"] =~ "Connect with #{label} to use Antigravity"
        assert out["auth"] == %{"status" => "unauthenticated", "type" => method, "label" => label}
        forget(:unauthenticated)
      end
    end

    defp access(dir, method, fields) do
      {settings, version} = HalC2.Settings.get()
      agy = runnable(Path.join(dir, "bin/agy"))
      config = Map.merge(%{"authMethod" => method, "binaryPath" => agy}, fields)

      {:ok, _} =
        HalC2.Settings.put(
          put_in(settings, [Access.key("providers", %{}), "antigravity"], config),
          version
        )

      entry = %{"enabled" => true, "status" => "ready", "auth" => %{"status" => "unknown"}}
      Antigravity.entry_fields(entry, "antigravity")
    end

    defp forget(key), do: :persistent_term.erase({HalC2.Acp, "antigravity", key})
  end

  defp runnable(path) do
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, "#!/bin/sh\n")
    File.chmod!(path, 0o755)
    path
  end
end

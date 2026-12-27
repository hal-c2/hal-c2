defmodule HalC2.AcpSignInTest do
  @moduledoc """
  What `HalC2.Acp.SignIn` keeps of a registry agent's sign-in, and when it reads as none.
  No agent runs here, and the registry is an index in memory.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias HalC2.Acp.SignIn

  @moduletag :tmp_dir

  # Short enough to be guessed back from a plain digest.
  @pin "4711"

  setup %{tmp_dir: dir} do
    HalC2.Test.Mc.Host.home(%{mc: %{home: dir}})
    Application.put_env(:hal_c2, :home, dir)
    Application.put_env(:hal_c2, :acp_registry_url, "http://127.0.0.1:1/registry.json")
    offers("1.0.0")
    start_supervised!(HalC2.Settings)

    on_exit(fn ->
      for id <- ~w(work home other), do: SignIn.forget_methods(id)
      for id <- ~w(work home other), do: HalC2.Acp.forget(id)
      :persistent_term.erase({HalC2.Acp.Catalog, :index})
      Application.delete_env(:hal_c2, :acp_registry_url)
    end)

    put(%{
      "work" => instance("acme", %{"environment" => [variable("ACME_PIN", @pin)]}),
      "home" => instance("acme"),
      "other" => instance("beta")
    })

    :ok
  end

  # The registry as the MC last read it, at `version`.
  defp offers(version) do
    platform = HalC2.Acp.Catalog.platform()

    agents =
      for id <- ~w(acme beta) do
        %{
          "id" => id,
          "name" => id,
          "version" => version,
          "distribution" => %{"binary" => %{platform => %{"archive" => "", "cmd" => "./#{id}"}}}
        }
      end

    index = {System.system_time(:millisecond), agents}
    HalC2.PersistentTerm.put({HalC2.Acp.Catalog, :index}, index)
  end

  defp instance(agent, fields \\ %{}),
    do:
      Map.merge(
        %{"driver" => "acpRegistry", "enabled" => false, "config" => %{"agentId" => agent}},
        fields
      )

  defp variable(name, value), do: %{"name" => name, "value" => value, "sensitive" => true}

  defp put(instances) do
    {settings, version} = HalC2.Settings.get()

    {:ok, _} =
      HalC2.Settings.put(Map.put(settings, "providerInstances", instances), version)
  end

  defp update(id, fun),
    do: put(Map.update!(HalC2.Settings.settings()["providerInstances"], id, fun))

  defp signed_in(id), do: SignIn.confirm(id, SignIn.made_with(id))

  defp record(id), do: Path.join([HalC2.Paths.data_dir(), "provider-auth", file(id)])
  defp file(id), do: "acp-sign-in-" <> Base.url_encode64(id, padding: false) <> ".json"

  test "a sign-in counts for the instance it was made with, and for no other" do
    refute SignIn.confirmed?("work")
    signed_in("work")
    assert SignIn.confirmed?("work")
    refute SignIn.confirmed?("home")

    # Nor when its record is put in another's place.
    File.cp!(record("work"), record("home"))
    refute SignIn.confirmed?("home")
  end

  test "the record is the user's own file and says nothing of a variable's value" do
    signed_in("work")
    assert Bitwise.band(File.stat!(record("work")).mode, 0o777) == 0o600
    text = File.read!(record("work"))
    assert %{"version" => 1, "madeWith" => digest} = kept = JSON.decode!(text)
    assert map_size(kept) == 2
    refute text =~ @pin

    # Another MC's key gives another digest, so nobody can try every value without it.
    signed_in("work")
    assert JSON.decode!(File.read!(record("work")))["madeWith"] == digest
    :ok = HalC2.Secrets.put("mcp-fingerprint-key", :crypto.strong_rand_bytes(32))
    refute SignIn.made_with("work") == digest
    refute SignIn.confirmed?("work")
  end

  test "a changed variable is another sign-in, and the same one again is not" do
    signed_in("work")
    update("work", &Map.put(&1, "environment", [variable("ACME_PIN", "4712")]))
    refute SignIn.confirmed?("work")
    update("work", &Map.put(&1, "environment", [variable("ACME_PIN", @pin)]))
    assert SignIn.confirmed?("work")
  end

  test "the method an instance's threads sign in with has no part in its sign-in" do
    signed_in("work")
    update("work", &put_in(&1, ["config", "authMethodId"], "acme-key"))
    assert SignIn.confirmed?("work")
  end

  test "a setting a client saves empty is one that is not set" do
    signed_in("work")
    update("work", &put_in(&1, ["config", "commandPath"], ""))
    assert SignIn.confirmed?("work")
  end

  test "a sign-in whose instance changed before it was done is not remembered as its own" do
    started_with = SignIn.made_with("work")
    update("work", &Map.put(&1, "environment", []))
    SignIn.confirm("work", started_with)
    refute SignIn.confirmed?("work")
  end

  test "a record that cannot be read is no sign-in, and no crash" do
    signed_in("work")
    good = File.read!(record("work"))
    digest = JSON.decode!(good)["madeWith"]

    for bad <- [
          "",
          binary_part(good, 0, 20),
          "null",
          "[]",
          <<0, 255>>,
          "{}",
          JSON.encode!(%{"version" => 2, "madeWith" => digest}),
          JSON.encode!(%{"madeWith" => digest}),
          JSON.encode!(%{"version" => 1, "madeWith" => nil}),
          JSON.encode!(%{"version" => 1, "madeWith" => %{"digest" => digest}})
        ] do
      File.write!(record("work"), bad)
      refute SignIn.confirmed?("work"), "a record of #{inspect(bad)}"
    end

    # Signing in again puts it right, whatever was in its place.
    signed_in("work")
    assert SignIn.confirmed?("work")
    File.rm!(record("work"))
    File.mkdir_p!(record("work"))
    refute SignIn.confirmed?("work")
    assert capture_log(fn -> signed_in("work") end) =~ "could not remember the sign-in of work"
  end

  test "without the MC's key nothing is remembered" do
    signed_in("work")
    key = Path.join([HalC2.Paths.data_dir(), "secrets", "mcp-fingerprint-key.bin"])
    File.rm!(key)
    File.mkdir_p!(key)

    log =
      capture_log(fn ->
        refute SignIn.confirmed?("work")
        assert SignIn.made_with("work") == nil
        assert SignIn.confirm("home", SignIn.made_with("home")) == :ok
      end)

    assert log =~ "ACP sign-ins are not remembered"
    refute File.exists?(record("home"))
  end

  test "an instance of another driver, and one that is gone, has no sign-in to remember" do
    assert SignIn.made_with("cursor") == nil
    assert SignIn.confirm("cursor", nil) == :ok
    refute SignIn.confirmed?("cursor")
    refute SignIn.confirmed?("nobody")

    # Settings hold what a client wrote, such as a config that is no map.
    update("work", &Map.put(&1, "config", "acme"))
    refute SignIn.confirmed?("work")
  end

  test "signing out forgets every instance that shares the login, and only those" do
    for id <- ~w(work home other), do: signed_in(id)
    SignIn.forget_login("work")
    assert Enum.map(~w(work home other), &SignIn.confirmed?/1) == [false, false, true]
  end

  test "an instance that is removed or runs another agent takes its record along" do
    for id <- ~w(work home), do: signed_in(id)
    put(Map.delete(HalC2.Settings.settings()["providerInstances"], "work"))
    refute File.exists?(record("work"))
    update("home", &put_in(&1, ["config", "agentId"], "beta"))
    refute File.exists?(record("home"))
  end

  describe "methods/2" do
    # Counts the reads of the agent, which offers `methods`.
    defp read(id, answer) do
      test = self()

      result =
        SignIn.methods(id, fn ->
          send(test, :read)
          answer
        end)

      {result, asked?()}
    end

    defp asked? do
      receive do
        :read -> true
      after
        0 -> false
      end
    end

    test "are read once for a version, and again for the next" do
      assert read("home", {:ok, [%{"id" => "a"}]}) == {{:ok, [%{"id" => "a"}]}, true}
      assert read("home", {:ok, []}) == {{:ok, [%{"id" => "a"}]}, false}
      offers("1.1.0")
      assert read("home", {:ok, []}) == {{:ok, []}, true}
      assert read("home", {:ok, [%{"id" => "b"}]}) == {{:ok, []}, false}
      SignIn.forget_methods("home")
      assert read("home", {:ok, [%{"id" => "b"}]}) == {{:ok, [%{"id" => "b"}]}, true}
    end

    test "are asked for again after a failure, and every time of an executable override" do
      assert read("home", {:error, "no"}) == {{:error, "no"}, true}
      assert read("home", {:ok, []}) == {{:ok, []}, true}
      update("home", &put_in(&1, ["config", "commandPath"], "/opt/acme-dev"))
      assert read("home", {:ok, []}) == {{:ok, []}, true}
      assert read("home", {:ok, []}) == {{:ok, []}, true}
    end

    test "read while a new version came out are not kept for either" do
      SignIn.methods("home", fn ->
        offers("1.1.0")
        {:ok, [%{"id" => "old"}]}
      end)

      assert read("home", {:ok, [%{"id" => "new"}]}) == {{:ok, [%{"id" => "new"}]}, true}
    end
  end
end

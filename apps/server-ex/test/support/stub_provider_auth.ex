defmodule HalC2.Test.StubProviderAuth do
  @moduledoc """
  A provider's sign-in for scenarios, standing in for every auth module of
  `HalC2.ProviderAuth` (`:provider_auth_module`): `use/1` puts it in place and
  the scenario's process hears of each sign-in and sign-out.

  A sign-in waits until the scenario ends. A sign-out says `{:stub_logout,
  instance, pid}` and then, if `use/1` was given `hold: true`, waits for
  `release/1`; it answers with `result:` (`:ok` by default). All instances share
  one saved login.
  """

  @doc "Puts the stub in place for the scenario."
  def use(opts \\ []) do
    HalC2.Test.Mc.World.put_app_env(:provider_auth_module, __MODULE__)
    HalC2.Test.Mc.World.put_app_env(:provider_auth_stub, Keyword.put(opts, :test, self()))
  end

  @doc "Lets a held sign-out finish."
  def release(pid), do: send(pid, :release)

  def methods(_instance), do: {:ok, []}

  def login_key(_instance), do: {"stub", "shared"}

  def login(instance, _method, _server, _flow) do
    send(opts()[:test], {:stub_login, instance, self()})

    receive do
      :release -> :ok
    after
      600_000 -> :ok
    end
  end

  def logout(instance, _session) do
    opts = opts()
    send(opts[:test], {:stub_logout, instance, self()})

    if opts[:hold] do
      receive do
        :release -> :ok
      after
        60_000 -> :ok
      end
    end

    Keyword.get(opts, :result, :ok)
  end

  defp opts, do: Application.get_env(:hal_c2, :provider_auth_stub, [])
end

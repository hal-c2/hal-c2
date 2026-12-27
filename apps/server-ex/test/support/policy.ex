defmodule HalC2.Test.Policy do
  @moduledoc """
  The managed policy of a test's machine (`HalC2.ManagedPolicy`): a file in the test's own
  folder, owned by whoever runs the tests, never this machine's. The MC reads it when it
  next starts (`HalC2.Test.Mc`), or at once with `HalC2.ManagedPolicy.load/0`. The machine
  has none again when the test ends.
  """

  @doc "A policy of `Acme` with `settings` as `{value, locked?}` by name, and `fields` over it."
  def document(settings, fields \\ %{}) do
    settings =
      Map.new(settings, fn {key, {value, locked}} ->
        {key, %{"value" => value, "locked" => locked}}
      end)

    Map.merge(%{"schemaVersion" => 1, "organization" => "Acme", "settings" => settings}, fields)
  end

  @doc """
  Deploys `policy`, a document or the text of one, as the file, until the test ends.
  Returns its path.
  """
  def deploy(dir, policy) do
    until_test_ends()
    write(dir, policy)
  end

  @doc "`deploy/2` for a process that is not a test's: whoever calls it calls `remove/0`."
  def write(dir, policy) do
    text = if is_binary(policy), do: policy, else: JSON.encode!(policy)
    folder = Path.join(dir, "managed-policy")
    path = Path.join(folder, "policy.json")
    File.mkdir_p!(folder)
    File.write!(path, text)
    # Whatever the umask of whoever runs the tests.
    File.chmod!(folder, 0o755)
    File.chmod!(path, 0o644)
    put_env(managed_policy_path: path, managed_policy_owner: File.stat!(path).uid)
    path
  end

  @doc "Deploys `policy` through the system's own store, under a name of the test's."
  def deploy_natively(policy) do
    until_test_ends()
    put_env(managed_policy_native: {:ok, "the test's own store", JSON.encode!(policy)})
  end

  @doc "The app environment that makes an MC in a VM of its own read what was deployed here."
  def app_env do
    for key <- [:managed_policy_path, :managed_policy_owner, :managed_policy_native],
        {:ok, value} <- [Application.fetch_env(:hal_c2, key)],
        do: {key, value}
  end

  @doc "Takes the policy off the machine; the MC keeps what it read until it starts again."
  def remove do
    for {key, _} <- app_env(), do: Application.delete_env(:hal_c2, key)
    :ok
  end

  defp put_env(env), do: Application.put_all_env(hal_c2: env)

  defp until_test_ends do
    ExUnit.Callbacks.on_exit(__MODULE__, fn ->
      remove()
      HalC2.ManagedPolicy.load()
    end)
  end
end

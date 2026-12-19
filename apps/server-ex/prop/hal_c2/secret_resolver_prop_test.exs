defmodule HalC2.SecretResolverPropTest do
  @moduledoc """
  `HalC2.SecretResolver` holding two 1Password references, each read by its own provider
  instance, against a model of what it read, with `test/support/fake_op.sh` as `op`: save the
  references, change or remove a value in the vault, lock or unlock it, refresh, check
  one reference, and restart the resolver as the MC starting would.

  What is held changes only when it is read: the first read once settings name them, a
  refresh, a check, or a restart. A read gets the vault's value, or fails while the vault
  is locked or lacks it; a refresh or check that fails keeps a value that worked, and a
  check answers whether its fresh read worked. A refresh or check names exactly the
  instances that read a reference whose held value it changed, the ones to start again.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.SecretResolver
  alias HalC2.Settings

  @moduletag timeout: :infinity

  @refs ["op://v/a/f", "op://v/b/f"]
  @values ["one", "two words"]
  # The instance that reads each reference.
  @readers %{"op://v/a/f" => "instA", "op://v/b/f" => "instB"}
  @provider %{
    "kind" => "one_password",
    "label" => "Work",
    "config" => %{"account" => "team.1password.com"}
  }

  property "held secrets change only when read, and a failed fresh read keeps a value",
    numtests: HalC2.Prop.numtests(30),
    max_size: 20 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            home = HalC2.Prop.scratch_home("secret-resolver")
            fake_op(home)
            HalC2.Prop.start_services([Settings, SecretResolver])
            {history, state, result} = run_commands(__MODULE__, cmds)
            HalC2.Prop.stop_services()

            (result == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  defp fake_op(home) do
    op = Path.join(home, "op")
    bin = Path.join(op, "bin")
    File.mkdir_p!(bin)
    File.cp!(Path.expand("../../test/support/fake_op.sh", __DIR__), Path.join(bin, "op"))
    File.chmod!(Path.join(bin, "op"), 0o755)
    File.touch!(Path.join(op, "vault"))
    HalC2.Prop.put_system_env("FAKE_OP_DIR", op)
    HalC2.Prop.put_system_env("PATH", bin <> ":" <> System.get_env("PATH", ""))
  end

  # --- model ------------------------------------------------------------------

  # saved: settings name both references. vault: what 1Password holds for each.
  # held: what the resolver must hold for each, `{:ok, value}` or `:error`.
  def initial_state,
    do: %{saved: false, locked: false, vault: Map.new(@refs, &{&1, nil}), held: %{}}

  def command(%{saved: false}) do
    frequency([
      {3, {:call, __MODULE__, :save, []}},
      {2, {:call, __MODULE__, :set_value, [oneof(@refs), oneof([nil | @values])]}},
      {1, {:call, __MODULE__, :lock, [boolean()]}}
    ])
  end

  def command(_state) do
    frequency([
      {3, {:call, __MODULE__, :set_value, [oneof(@refs), oneof([nil | @values])]}},
      {2, {:call, __MODULE__, :lock, [boolean()]}},
      {2, {:call, __MODULE__, :reload, []}},
      {2, {:call, __MODULE__, :check, [oneof(@refs)]}},
      {1, {:call, __MODULE__, :restart, []}}
    ])
  end

  def precondition(%{saved: saved}, {:call, _, :save, []}), do: not saved
  def precondition(%{saved: saved}, {:call, _, call, _}) when call in [:reload, :check], do: saved
  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, :save, []}),
    do: %{state | saved: true, held: Map.new(@refs, &{&1, read(state, &1)})}

  def next_state(state, _result, {:call, _, :set_value, [ref, value]}),
    do: put_in(state.vault[ref], value)

  def next_state(state, _result, {:call, _, :lock, [locked]}), do: %{state | locked: locked}

  def next_state(state, _result, {:call, _, :reload, []}),
    do: Enum.reduce(@refs, state, &fresh(&2, &1))

  def next_state(state, _result, {:call, _, :check, [ref]}), do: fresh(state, ref)

  def next_state(state, _result, {:call, _, :restart, []}),
    do: %{state | held: Map.new(@refs, &{&1, read(state, &1)})}

  # A read: the vault's value, unless the vault is locked or lacks one.
  defp read(%{locked: locked, vault: vault}, ref) do
    if not locked and vault[ref], do: {:ok, vault[ref]}, else: :error
  end

  defp fresh(state, ref) do
    case {read(state, ref), state.held[ref]} do
      {:error, {:ok, _} = kept} -> put_in(state.held[ref], kept)
      {result, _} -> put_in(state.held[ref], result)
    end
  end

  def postcondition(state, {:call, _, :check, [ref]} = call, result) do
    next = next_state(state, nil, call)

    case result do
      {:ok, changed} -> match?({:ok, _}, read(state, ref)) and changed?(state, next, changed)
      {:error, _} -> read(state, ref) == :error and changed?(state, next, [])
    end and holds?(next)
  end

  def postcondition(state, {:call, _, :reload, []} = call, changed) do
    next = next_state(state, nil, call)
    changed?(state, next, changed) and holds?(next)
  end

  def postcondition(state, call, _result), do: holds?(next_state(state, nil, call))

  # `changed` names the readers of each reference whose handed-out value moved.
  defp changed?(before, next, changed) do
    expected =
      for ref <- @refs, value(before.held[ref]) != value(next.held[ref]), do: @readers[ref]

    Enum.sort(changed) == expected
  end

  defp value({:ok, value}), do: value
  defp value(_held), do: nil

  defp holds?(state) do
    Enum.all?(@refs, fn ref ->
      case {state.saved, state.held[ref], SecretResolver.status(ref(ref))} do
        {false, _, :unknown} -> true
        {true, {:ok, value}, {:ok, value}} -> true
        {true, :error, {:error, _}} -> true
        _ -> false
      end
    end)
  end

  # --- commands ---------------------------------------------------------------

  def save do
    {settings, version} = Settings.get()

    instances =
      Map.new(@readers, fn {ref, instance} ->
        environment = [%{"name" => "VAR", "value" => "", "secret" => ref(ref)}]
        {instance, %{"driver" => "claudeAgent", "environment" => environment}}
      end)

    settings =
      settings
      |> Map.put("secretProviders", %{"work" => @provider})
      |> Map.put("providerInstances", instances)

    {:ok, _} = Settings.put(settings, version)
    SecretResolver.await_idle()
  end

  def set_value(ref, value) do
    path = Path.join(System.fetch_env!("FAKE_OP_DIR"), "vault")

    lines =
      path
      |> File.read!()
      |> String.split("\n", trim: true)
      |> Enum.reject(&String.starts_with?(&1, ref <> "\t"))

    lines = if value, do: lines ++ ["#{ref}\t#{value}"], else: lines
    File.write!(path, Enum.map_join(lines, &(&1 <> "\n")))
    SecretResolver.await_idle()
  end

  def lock(locked) do
    path = Path.join(System.fetch_env!("FAKE_OP_DIR"), "locked")
    if locked, do: File.touch!(path), else: File.rm_rf!(path)
    SecretResolver.await_idle()
  end

  def reload, do: SecretResolver.reload()

  def check(ref), do: SecretResolver.check(ref(ref))

  def restart do
    HalC2.Prop.restart_service(SecretResolver)
    SecretResolver.await_idle()
  end

  defp ref(reference), do: %{"provider" => "work", "reference" => reference}
end

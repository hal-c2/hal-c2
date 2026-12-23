defmodule HalC2.Upgrade.ReleaseTest do
  use ExUnit.Case, async: true

  alias HalC2.Upgrade.Release

  defmodule Provider do
    @behaviour Config.Provider
    def init(state), do: state
    def load(config, value), do: Config.Reader.merge(config, hal_c2: [from_runtime: value])
  end

  test "the new environment is the running one under the new sys.config" do
    running = [hal_c2: [port: 3780, home: "/h"], logger: [level: :info]]

    config = Release.config(running, hal_c2: [port: 3790])
    assert Enum.sort(config[:hal_c2]) == [home: "/h", port: 3790]
    assert config[:logger] == [level: :info]
  end

  test "the release's config providers run over its sys.config, as at boot" do
    provider =
      struct(Config.Provider, providers: [{Provider, :yes}], extra_config: [hal_c2: [extra: 1]])

    sys = [hal_c2: [port: 3790], elixir: [config_provider_init: provider]]
    config = Release.config([hal_c2: [port: 3780]], sys)

    assert config[:hal_c2][:port] == 3790
    assert config[:hal_c2][:extra] == 1
    assert config[:hal_c2][:from_runtime] == :yes
  end

  # An update in place evaluates the new release's runtime.exs in the running MC, on the old
  # version's modules. One from before `HalC2.Service.claim_launch/0` still has the unit's
  # variables, and none before `service.env` has `HalC2.Service.Env`: this VM has no HAL-C2
  # module at all.
  test "runtime.exs evaluates in a service's MC that has none of the new modules" do
    runtime = Path.join(Path.dirname(Mix.Project.project_file()), "config/runtime.exs")
    code = "IO.inspect(Config.Reader.read!(hd(System.argv()), env: :prod)[:hal_c2][:port])"
    env = [{"HAL_C2_WAIT_FOR_HOME", "1"}, {"HAL_C2_MC_PORT", "4001"}, {"ERL_LIBS", nil}]

    assert System.cmd("elixir", ["-e", code, runtime], env: env, stderr_to_stdout: true) ==
             {"4001\n", 0}
  end

  test "a struct in the environment, as a release's config provider, goes in sys.config" do
    provider = struct(Config.Provider, providers: [{Provider, :yes}])
    config = [elixir: [config_provider_init: provider], hal_c2: [on_start: &is_atom/1]]

    assert {[elixir: [config_provider_init: ^provider], hal_c2: []], [{:hal_c2, :on_start, _}]} =
             Release.split_literal(config)
  end

  test "why an install failed is said in words" do
    assert Release.describe({:code_change_failed, self(), Foo, ~c"1", :badarg}) =~
             "Foo could not migrate"

    assert Release.describe({:old_processes, HalC2.Upgrade.ReleaseTest.Nobody}) ==
             "HalC2.Upgrade.ReleaseTest.Nobody is still run on the code of the update before"
  end
end

defmodule HalC2.Upgrade.ReleaseSaslTest do
  use ExUnit.Case, async: false

  alias HalC2.Upgrade.Release

  # The release handler loads more of SASL as it runs (`misc_supp`), so SASL has to be
  # on the code path even once `release_handler` is loaded and the path was reset.
  test "SASL goes back on the code path while the release handler stays loaded" do
    root = to_string(:code.root_dir())
    :ok = Release.load_sasl(root)
    {:module, :release_handler} = Code.ensure_loaded(:release_handler)
    paths = :code.get_path()
    on_exit(fn -> :code.set_path(paths) end)

    :code.set_path(Enum.reject(paths, &String.contains?(to_string(&1), "/sasl-")))
    assert :code.where_is_file(~c"misc_supp.beam") == :non_existing

    assert :ok = Release.load_sasl(root)
    assert :code.where_is_file(~c"misc_supp.beam") != :non_existing
  end
end

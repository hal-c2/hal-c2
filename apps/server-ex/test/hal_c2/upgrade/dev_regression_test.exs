defmodule HalC2.Upgrade.DevRegressionTest do
  @moduledoc """
  `mise run mc:reload` whose relup failed past the point of no return had the release
  handler restart the node (`init:restart/0`) on the dev release's boot script, not
  on the one the MC started with. That script starts `logger` from a stub `.app` with
  no default environment, so the node died at boot: `:handle_otp_reports` was not set.
  """

  use ExUnit.Case, async: false

  alias HalC2.Upgrade.Dev

  @moduletag :tmp_dir

  setup do
    before =
      case :init.get_argument(:boot) do
        {:ok, [[boot | _] | _]} -> boot
        _ -> String.to_charlist(Path.join([to_string(:code.root_dir()), "bin", "start"]))
      end

    on_exit(fn -> :ok = :init.make_permanent(before, false) end)
    %{before: before}
  end

  test "a dev release made permanent leaves the node restarting on the boot it started with",
       %{tmp_dir: rel_dir, before: before} do
    # What `release_handler:make_permanent/1` does to `init` before `keep_boot/1` runs.
    release_boot = String.to_charlist(Path.join([rel_dir, "0.0.1-dev.1", "start"]))
    :ok = :init.make_permanent(release_boot, false)

    Dev.keep_boot(rel_dir)

    assert {:ok, [[boot | _] | _]} = :init.get_argument(:boot)
    refute boot == release_boot

    # The test VM, like `mix hal_c2.server`, started on OTP's own boot script.
    assert boot == before
  end

  # `mise run mc:reload` after the MC came to need `:xmerl` failed with systools'
  # "Undefined applications: [xmerl]". A reload only swaps code; starting an OTP
  # application the MC newly needs is a restart's job, and the reload says so.
  test "an OTP application the MC newly needs is named, not built into the release",
       %{tmp_dir: tmp} do
    lib = Path.join(tmp, "lib")
    write_app(lib, :hal_c2, [:kernel, :xmerl, :new_dep])
    write_app(lib, :new_dep, [:kernel])

    running = [{:kernel, "10.0", "/otp/lib/kernel-10.0"}, {:hal_c2, "0.1.0", "/b/hal_c2"}]
    assert Dev.new_otp_apps(lib, running) == [:xmerl]
    assert Dev.new_otp_apps(lib, [{:xmerl, "2.0", "/otp/lib/xmerl-2.0"} | running]) == []
  end

  # Mix lists an optional dependency in `applications` too, whether or not it was
  # fetched, so every reload was refused for Req's `:brotli` and the like.
  test "an optional application that is absent is not newly needed, unless another requires it",
       %{tmp_dir: tmp} do
    lib = Path.join(tmp, "lib")
    write_app(lib, :hal_c2, [:kernel, :req])
    write_app(lib, :req, [:kernel, :brotli, :plug], optional_applications: [:brotli, :plug])
    # An optional dependency the build has brings what it requires along.
    write_app(lib, :plug, [:kernel, :xmerl, :table], optional_applications: [:table])

    running = [{:kernel, "10.0", "/otp/lib/kernel-10.0"}, {:hal_c2, "0.1.0", "/b/hal_c2"}]
    assert Dev.new_otp_apps(lib, running) == [:xmerl]
    assert Dev.new_otp_apps(lib, [{:xmerl, "2.0", "/otp/lib/xmerl-2.0"} | running]) == []

    write_app(lib, :hal_c2, [:kernel, :req, :brotli])
    assert Enum.sort(Dev.new_otp_apps(lib, running)) == [:brotli, :xmerl]
  end

  test "a reload whose MC newly needs an OTP application asks for a restart",
       %{tmp_dir: tmp} do
    previous = Application.get_env(:hal_c2, :home)
    Application.put_env(:hal_c2, :home, {:root, Path.join(tmp, "home")})
    on_exit(fn -> Application.put_env(:hal_c2, :home, previous) end)

    # A build whose MC needs two OTP applications this node has never loaded.
    write_app(Path.join([tmp, "build", "lib"]), :hal_c2, [:kernel, :otp_b, :otp_a])

    assert Dev.reload(Path.join(tmp, "build")) ==
             {:error,
              "this needs a restart: the MC newly needs OTP applications (otp_a, otp_b), and a reload only swaps code"}
  end

  defp write_app(lib, name, deps, keys \\ []) do
    ebin = Path.join([lib, to_string(name), "ebin"])
    File.mkdir_p!(ebin)
    keys = [vsn: ~c"0.1.0", modules: [], applications: deps] ++ keys

    File.write!(
      Path.join(ebin, "#{name}.app"),
      :io_lib.format(~c"~p.~n", [{:application, name, keys}])
    )
  end
end

defmodule Mix.Tasks.HalC2.Microvm.Image do
  @shortdoc "Builds the pinned agent microVM tools, kernel and guest initramfs"

  use Mix.Task

  @moduledoc """
  Builds the x86_64 agent microVM image under an explicit scratch MC home:

      HAL_C2_MC_HOME=/path/to/scratch mix hal_c2.microvm.image --work /path/to/build

  No server is started. Requiring the scratch home keeps a build out of the live
  HAL-C2 and HAL-C2 development installations.
  """

  @impl true
  def run(args) do
    home =
      System.get_env("HAL_C2_MC_HOME") ||
        Mix.raise(
          "Set HAL_C2_MC_HOME to a scratch MC home before building the agent microVM image."
        )

    {opts, rest} = OptionParser.parse!(args, strict: [work: :string])

    if rest != [], do: Mix.raise("usage: mix hal_c2.microvm.image [--work DIR]")

    Application.put_env(:hal_c2, :home, {:mc, Path.expand(home)})
    output = Path.join([HalC2.Paths.cache_dir(), "agent-microvm", "x86_64"])
    script = Path.join([:code.priv_dir(:hal_c2), "agent-microvm", "build.sh"])
    args = ["--output", output] ++ Enum.flat_map(opts, fn {:work, dir} -> ["--work", dir] end)
    {_, 0} = System.cmd(script, args, into: IO.stream(), stderr_to_stdout: true)
  end
end

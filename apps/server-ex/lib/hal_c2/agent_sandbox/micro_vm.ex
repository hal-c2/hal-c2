defmodule HalC2.AgentSandbox.MicroVM do
  @moduledoc """
  The Linux microVM containment tier. Cloud Hypervisor boots the pinned kernel
  and initramfs on KVM with two vCPUs, 1 GiB and no network device. A native
  launcher owns the VMM and one virtiofsd per checked mount. Provider stdio and
  the launch request cross virtio-vsock, so provider adapters keep their normal
  subprocess protocol and durable sessions still work.

  A launch runs in a private folder of its own. The request in it holds the agent's whole
  environment, so the launcher removes it as soon as it has read it; the folder goes with
  the launch (`HalC2.AgentSandbox.MicroVM.RunDirs`).

  The image is never downloaded during a turn. `mix hal_c2.microvm.image` builds
  it under the MC's cache directory; a missing KVM device, VMM, launcher or image
  fails the turn instead of falling back to an uncontained process, and so does an
  image whose guest is another version's, which may lack what this one relies on.
  """

  @behaviour HalC2.AgentSandbox

  alias HalC2.AgentSandbox.Carried
  alias HalC2.AgentSandbox.MicroVM.{Mounts, RunDirs}

  @purpose "The agent microVM"
  @proxy_port 39_281
  @files [
    "cloud-hypervisor",
    "vmlinux",
    "virtiofsd",
    "hal-c2-agent-microvm",
    "initramfs.cpio.gz",
    "guest_agent.py"
  ]

  @impl true
  def check do
    with :ok <- platform(),
         :ok <- kvm(),
         {:ok, paths} <- image_paths() do
      Enum.reduce_while(paths, :ok, fn {name, path}, :ok ->
        cond do
          not File.regular?(path) ->
            {:halt,
             {:error, "#{@purpose} has no #{name} at #{path}. Run `mix hal_c2.microvm.image`."}}

          name in ["cloud-hypervisor", "virtiofsd", "hal-c2-agent-microvm"] and
              not executable?(path) ->
            {:halt, {:error, "#{@purpose}'s #{name} is not executable: #{path}."}}

          name == "guest_agent.py" and not this_guest?(path) ->
            {:halt,
             {:error,
              "#{@purpose}'s image was built for another version of HAL-C2. " <>
                "Run `mix hal_c2.microvm.image` again."}}

          true ->
            {:cont, :ok}
        end
      end)
    end
  end

  @doc "The guest loopback port of the MC's egress proxy."
  def proxy_port(%{mc_port: @proxy_port}), do: @proxy_port + 1
  def proxy_port(_spec), do: @proxy_port

  @doc """
  None yet: the guest has no SSH bridge to the proxy or the user's SSH agent, so git in
  the microVM uses HTTPS remotes.
  """
  @impl true
  def ssh_proxy(_spec), do: nil

  @impl true
  def wrap(argv, env, spec) do
    case request(argv, env, spec) do
      {:ok, request, launcher} -> [launcher, request]
      {:error, reason} -> raise ArgumentError, reason
    end
  end

  @doc "Writes the private launch request and returns its path and the native launcher."
  @spec request([String.t()], [{String.t(), String.t()}], map) ::
          {:ok, String.t(), String.t()} | {:error, String.t()}
  def request(argv, env, spec) do
    # The project's own variables are the guest's alone, never what decides its mounts.
    {_argv, guest_env} = guest_launch(argv, Carried.reveal(env))
    {argv, env} = guest_launch(argv, env)

    with :ok <- check(),
         {:ok, paths} <- image_paths(),
         {:ok, mounts} <- Mounts.resolve(spec, argv, env),
         :ok <- create_writable_mounts(mounts),
         {:ok, run_dir} <- RunDirs.make() do
      with {:error, _} = error <- write_request(run_dir, argv, guest_env, spec, paths, mounts) do
        RunDirs.remove(run_dir)
        error
      end
    end
  end

  defp write_request(run_dir, argv, env, spec, paths, mounts) do
    # The longest socket path the launcher binds in the folder.
    if byte_size(Path.join(run_dir, "vsock.sock_1026")) > 100 do
      {:error,
       "#{@purpose}'s runtime socket path is too long; set XDG_RUNTIME_DIR to a shorter path."}
    else
      %{uid: uid, gid: gid} = File.stat!(HalC2.Paths.user_home())

      request = %{
        version: 1,
        run_dir: run_dir,
        vmm: paths["cloud-hypervisor"],
        virtiofsd: paths["virtiofsd"],
        kernel: paths["vmlinux"],
        rootfs: paths["initramfs.cpio.gz"],
        # The guest's own start check (`HalC2.Subprocess.Priority.checked/1`): outside,
        # the nice prelude sees only the launcher.
        argv: HalC2.Subprocess.Priority.checked(argv),
        env: Map.new(env),
        cwd: spec.workspace,
        uid: uid,
        gid: gid,
        mounts:
          Enum.map(mounts, fn mount ->
            %{
              mount
              | mode:
                  if(mount.mode == :rw_no_delete, do: "rw-no-delete", else: to_string(mount.mode)),
                kind: to_string(mount.kind)
            }
          end),
        proxy_socket: spec.endpoint.socket,
        proxy_port: proxy_port(spec),
        mc_port: spec.mc_port
      }

      path = Path.join(run_dir, "request.json")

      with {:ok, json} <- encode(request),
           :ok <- HalC2.Paths.write_replace(path, json, 0o600) do
        {:ok, path, paths["hal-c2-agent-microvm"]}
      else
        {:error, reason} ->
          {:error, "#{@purpose} could not write its launch request: #{inspect(reason)}"}
      end
    end
  end

  # The reason names nothing of the request, which holds the agent's environment.
  defp encode(request) do
    {:ok, JSON.encode!(request)}
  rescue
    _ -> {:error, :not_text}
  end

  # JavaScript and Python installs can stay on their host mounts, but their
  # interpreter and common command-line tools come from the pinned guest.
  defp guest_launch(argv, env) do
    env = Enum.map(env, fn {name, value} -> {to_string(name), value} end)
    lookup = HalC2.AgentSandbox.lookup(env)
    path = Enum.join(["/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin", lookup.("PATH")], ":")
    env = List.keystore(env, "PATH", 0, {"PATH", path})

    case argv do
      [program | args] -> {[guest_runtime(program) | args], env}
      [] -> {[], env}
    end
  end

  defp guest_runtime(program) do
    case Path.basename(program) do
      name when name in ["node", "nodejs"] -> "/usr/bin/node"
      name when name in ["npm", "npx"] -> "/usr/bin/" <> name
      name when name in ["python", "python3", "python3.12"] -> "/usr/bin/python3"
      "git" -> "/usr/bin/git"
      "bash" -> "/bin/bash"
      "sh" -> "/bin/sh"
      "env" -> "/usr/bin/env"
      _ -> program
    end
  end

  # Mounts.resolve has canonicalized and authorized every host path before creation.
  # sobelow_skip ["Traversal.FileModule"]
  defp create_writable_mounts(mounts) do
    mounts
    |> Enum.filter(&(&1.mode in [:rw, :rw_no_delete]))
    |> Enum.reduce_while(:ok, fn mount, :ok ->
      case {mount.kind, File.exists?(mount.host)} do
        {_, true} ->
          {:cont, :ok}

        {:directory, false} ->
          case File.mkdir_p(mount.host) do
            :ok ->
              {:cont, :ok}

            {:error, reason} ->
              {:halt, {:error, "#{@purpose} could not create #{mount.host}: #{inspect(reason)}"}}
          end

        {:file, false} ->
          with :ok <- File.mkdir_p(Path.dirname(mount.host)),
               :ok <- File.touch(mount.host) do
            {:cont, :ok}
          else
            {:error, reason} ->
              {:halt, {:error, "#{@purpose} could not create #{mount.host}: #{inspect(reason)}"}}
          end
      end
    end)
  end

  defp image_paths do
    dir =
      config(:image_dir) || System.get_env("HAL_C2_AGENT_MICROVM_IMAGE") ||
        Path.join([HalC2.Paths.cache_dir(), "agent-microvm", arch()])

    paths = Map.new(@files, &{&1, Path.join(dir, &1)})
    staged = Path.join([:code.priv_dir(:hal_c2), "bin", "hal-c2-agent-microvm"])
    paths = if File.regular?(staged), do: %{paths | "hal-c2-agent-microvm" => staged}, else: paths
    {:ok, paths}
  end

  defp platform do
    case {Application.get_env(:hal_c2, :os_type, :os.type()), arch()} do
      {{:unix, :linux}, "x86_64"} ->
        :ok

      {{:unix, :linux}, arch} ->
        {:error, "#{@purpose} does not support #{arch} yet."}

      _ ->
        {:error, "#{@purpose} is supported only on Linux."}
    end
  end

  # The machine's architecture as users name it ("x86_64", "aarch64"), from the
  # first segment of the system architecture triple; it also names the image
  # directory, so an unsupported machine's (missing) image is looked for under
  # its own name. Only x86_64 is supported today (#2012).
  defp arch do
    arch =
      Application.get_env(
        :hal_c2,
        :system_architecture,
        :erlang.system_info(:system_architecture)
      )
      |> to_string()

    if String.contains?(arch, "x86_64") or String.contains?(arch, "amd64") do
      "x86_64"
    else
      case String.split(arch, "-", parts: 2) do
        [name | _] when name != "" -> name
        _ -> "this machine's architecture"
      end
    end
  end

  # The device is the fixed /dev/kvm; its application-env override is for tests.
  # sobelow_skip ["Traversal.FileModule"]
  defp kvm do
    path = config(:kvm) || "/dev/kvm"

    with {:ok, _stat} <- File.stat(path),
         {:ok, file} <- File.open(path, [:read, :write, :binary]) do
      File.close(file)
      :ok
    else
      {:error, :enoent} ->
        {:error, "#{@purpose} needs /dev/kvm, which this machine lacks."}

      {:error, reason} ->
        {:error, "#{@purpose} cannot open #{path} read-write: #{inspect(reason)}."}
    end
  end

  # `path` is a fixed name in the image folder; the other is the MC's own file.
  # sobelow_skip ["Traversal.FileModule"]
  defp this_guest?(path) do
    own = Path.join([:code.priv_dir(:hal_c2), "agent-microvm", "guest_agent.py"])

    with {:ok, guest} <- File.read(path), {:ok, ^guest} <- File.read(own) do
      true
    else
      _ -> false
    end
  end

  defp executable?(path), do: File.stat!(path).mode |> Bitwise.band(0o111) != 0

  defp config(key), do: Application.get_env(:hal_c2, :agent_microvm, [])[key]
end

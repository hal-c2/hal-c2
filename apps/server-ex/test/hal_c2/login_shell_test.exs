defmodule HalC2.LoginShellTest do
  use ExUnit.Case, async: true

  import HalC2.Test.Shell, only: [sh: 1]

  alias HalC2.LoginShell

  @moduletag :tmp_dir

  # Upstream #35617: the probe looked for `env` on the PATH the profile left. The fake
  # shells stand for one of sh's kind and for Nushell, which runs its own syntax.
  for {name, startup} <- [
        {"zsh", ~S(exec /bin/sh -c "$2")},
        {"nu",
         ~S"""
         case "$3" in *'^"/'*'/env" -0'*) ;; *) exit 3 ;; esac
         program=${3#*^\"}; program=${program%%\"*}
         start=${3#print \"}; start=${start%%\"*}
         finish=${3##*print -n \"}; finish=${finish%\"*}
         printf '%s\n' "$start"; "$program" -0; printf '%s' "$finish"
         """}
      ] do
    test "a #{name} profile that leaves the system's folders out of the PATH is read",
         %{tmp_dir: dir} do
      shell = Path.join(dir, unquote(name))

      File.write!(shell, """
      #!/bin/sh
      export PATH=#{sh(dir)} JAVA_HOME=/opt/profile-java
      #{unquote(startup)}
      """)

      File.chmod!(shell, 0o755)
      env = %{"PATH" => "/usr/bin:/bin", "HOME" => dir, "SHELL" => shell}
      changes = Map.new(LoginShell.changes(env, platform: {:unix, :linux}, retry_timeout: nil))
      assert changes["PATH"] == dir <> ":/usr/bin:/bin"
      assert changes["JAVA_HOME"] == "/opt/profile-java"
    end
  end
end

defmodule HalC2.LoginShellPropTest do
  @moduledoc """
  `HalC2.LoginShell.merge/2` over generated launcher and login-shell environments: the
  MC's PATH names the login shell's folders first, then the launcher's, each once and
  none dropped; a certificate, SSH agent or mise variable the launcher gave is kept,
  one it lacks comes from the login shell, and nothing else the login shell sets is
  taken. A merge with nothing new changes nothing.
  """

  use ExUnit.Case, async: true
  use PropCheck

  alias HalC2.LoginShell

  @filled ~w(SSL_CERT_FILE SSL_CERT_DIR NODE_EXTRA_CA_CERTS SSH_AUTH_SOCK MISE_SHELL __MISE_DIFF)
  @other ~w(EDITOR LANG FOO)

  property "the login shell adds folders and fills gaps, and never takes what the MC was given",
    numtests: HalC2.Prop.numtests(300),
    max_size: 20 do
    forall {env, login} <- {environment(), environment()} do
      changes = LoginShell.merge(env, login)
      merged = Map.merge(env, Map.new(changes))
      expected_path = Enum.uniq(folders(login) ++ folders(env))

      checks = [
        path: folders(merged) == expected_path,
        path_changed:
          Map.has_key?(Map.new(changes), "PATH") ==
            (expected_path != [] and Enum.join(expected_path, ":") != env["PATH"]),
        kept: Enum.all?(@filled ++ @other, &(blank?(env[&1]) or merged[&1] == env[&1])),
        filled:
          Enum.all?(
            @filled,
            &(not blank?(env[&1]) or blank?(login[&1]) or merged[&1] == login[&1])
          ),
        others: Enum.all?(@other, &(merged[&1] == env[&1])),
        idempotent: LoginShell.merge(merged, login) == []
      ]

      Enum.all?(checks, &elem(&1, 1))
      |> when_fail(
        IO.puts("""
        env     #{inspect(env)}
        login   #{inspect(login)}
        changes #{inspect(changes)}
        failed  #{inspect(for {name, false} <- checks, do: name)}
        """)
      )
      |> aggregate(path_changed: Map.has_key?(Map.new(changes), "PATH"))
    end
  end

  defp folders(env),
    do: env["PATH"] |> LoginShell.merge_path(nil) |> String.split(":", trim: true)

  defp blank?(value), do: value in [nil, ""] or String.trim(value) == ""

  defp environment do
    let {path, vars} <- {path(), list({oneof(@filled ++ @other), value()})} do
      vars = Map.new(vars)
      if path, do: Map.put(vars, "PATH", path), else: vars
    end
  end

  defp path do
    oneof([
      nil,
      let(
        dirs <- list(oneof(["/usr/bin", "/bin", "/opt/a", "/opt/b", "~/.cargo/bin", "", " "])),
        do: Enum.join(dirs, ":")
      )
    ])
  end

  defp value, do: oneof(["", " ", "/a", "/b", "x"])
end

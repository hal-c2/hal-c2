defmodule HalC2.Test.FakeMise do
  @moduledoc """
  A mise that knows `path:` tools. `mise which NAME` answers from the `mise.toml` of the
  folder it runs in or the nearest above it, else from the user's own configuration.
  `mise bin-paths` lists the folders of all the tools there, installed or not, and
  `mise config ls --json` names that configuration. Run by another name it is that tool's
  shim: it runs what `which` names, as long as it can read the user's trust records.
  """

  @script ~S"""
  #!/bin/sh
  config=${MISE_CONFIG_DIR:-$HOME/.config/mise}/config.toml
  dir=$PWD
  while [ "$dir" != / ] && [ ! -f "$dir/mise.toml" ]; do dir=$(dirname "$dir"); done
  [ ! -f "$dir/mise.toml" ] || config=$dir/mise.toml

  tools=$(sed -n 's/^[a-z]* = "path:\(.*\)"$/\1/p' "$config")

  name=${0##*/}
  if [ "$name" = mise ]; then
    if [ "$1" = bin-paths ]; then
      for tool in $tools; do
        [ -d "$tool/bin" ] && echo "$tool/bin" || echo "$tool"
      done
      exit 0
    fi
    if [ "$1" = config ]; then
      [ ! -f "$config" ] && echo "[]" || echo "[{\"path\": \"$config\"}]"
      exit 0
    fi
    [ "$1" = which ] || exit 1
    name=$2
  elif [ ! -d "${MISE_STATE_DIR:-$HOME/.local/state/mise}/trusted-configs" ]; then
    echo "mise ERROR Config files in $config are not trusted." >&2
    exit 1
  else
    shim=yes
  fi

  for tool in $tools; do
    for file in "$tool/$name" "$tool/bin/$name"; do
      [ -x "$file" ] || continue
      [ -z "$shim" ] || exec "$file" "$@"
      echo "$file"
      exit 0
    done
  done
  echo "mise ERROR $name is not a mise bin. Perhaps you need to install it first." >&2
  exit 1
  """

  @doc "Puts the program at `path`, whose name is to be `mise`, and returns it."
  def write!(path) do
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, @script)
    File.chmod!(path, 0o755)
    path
  end

  @doc "A configuration that has the tools `{name, folder}`, and an `[env]` with a token."
  def config(tools) do
    lines = for {name, dir} <- tools, do: ~s(#{name} = "path:#{dir}"\n)
    IO.iodata_to_binary(["[env]\nDEPLOY_TOKEN = \"s3cret\"\n[tools]\n" | lines])
  end
end

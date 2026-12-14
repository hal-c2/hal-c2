# shellcheck shell=bash disable=SC2034 # ljos_dylib is read by the tasks that source this
# Sourced (not a task: it is not executable) by the desktop's and the phone's
# dev tasks. On Linux their programs take Ljós from its shared runtime,
# libljos_dylib*.so (the crates' `dylib` feature), instead of each linking a
# static copy: the shell's eighty test programs were 1.5 GB apiece. It sets
# `ljos_dylib`, the arguments to pass cargo, and RUSTFLAGS.
#
# `-C prefer-dynamic` links std as a library too, which the runtime needs;
# naming the target, even this machine's, keeps the flag off build scripts
# and proc-macros, and puts the build under target/<triple>/. `cargo run` and
# `cargo test` find the runtime and std through the library path they set.
# Releases (release:desktop-ljos) stay static.
ljos_dylib=()
if [[ $(uname -s) == Linux ]]; then
  export RUSTFLAGS="${RUSTFLAGS:+$RUSTFLAGS }-C prefer-dynamic"
  ljos_dylib=(--features dylib --target "$(mise exec -- rustc -vV | sed -n 's/^host: //p')")
fi

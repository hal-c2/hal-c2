# Puts the Node mise.toml pins first on PATH; `source` it before anything that runs `node`
# or `npm`. mise keeps what comes before its own shims ahead of its tools, `mise run` and
# `mise exec` included, so another Node set up there (Vite+'s, say) would run instead.
pinned_node="$(mise which node)"
# Git Bash wants /c/…, not C:\….
if command -v cygpath >/dev/null; then pinned_node="$(cygpath -u "$pinned_node")"; fi
PATH="$(dirname "$pinned_node"):$PATH"
export PATH

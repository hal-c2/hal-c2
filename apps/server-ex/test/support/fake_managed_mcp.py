# Which MCP servers a fake `claude` starts beside an administrator's managed-mcp.json.
#
# Imported by the fakes when $FAKE_CLAUDE_MANAGED_MCP names that file. As Claude Code does:
# while the file exists only its servers start, and --strict-mcp-config is refused. Without
# it, the strict flag starts none and its absence starts the user's own, those of
# $CLAUDE_CONFIG_DIR/.claude.json. Each start appends its arguments, its servers and
# whether it asks for claude.ai's own to the file + ".log", a JSON line each.
import json, os, sys


def start(managed):
    strict = "--strict-mcp-config" in sys.argv
    if os.path.exists(managed):
        if strict:
            sys.stderr.write("Error: You cannot use --strict-mcp-config when an enterprise MCP config is present\n")
            sys.exit(1)
        servers = named(managed)
    else:
        servers = [] if strict else named(os.path.join(os.environ["CLAUDE_CONFIG_DIR"], ".claude.json"))
    with open(managed + ".log", "a") as f:
        f.write(json.dumps({"argv": sys.argv[1:], "servers": servers,
                            "claudeai": os.environ.get("ENABLE_CLAUDEAI_MCP_SERVERS")}) + "\n")


def named(path):
    with open(path, encoding="utf-8") as f:
        return sorted(json.load(f)["mcpServers"])

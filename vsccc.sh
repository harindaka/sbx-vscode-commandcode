#!/usr/bin/env bash
# Start, stop, or remove a sandbox from this kit for the current directory.
#
# Usage:
#   ./vsccc.sh up [NAME] [WORKSPACE]
#   ./vsccc.sh down [NAME]
#   ./vsccc.sh rm [NAME]
#   ./vsccc.sh ls
#
# 'up' is idempotent: it creates the sandbox if needed, starts it if it is
# stopped, then connects VS Code Desktop with the sandbox's workspace open.
#
# Defaults: NAME=command-code-agent, WORKSPACE=$PWD,
#           KIT=ghcr.io/harindaka/sbx-vscode-commandcode:0.1.3
# Override the kit with VSCCC_KIT (absolute path to a local kit, or another ref).
set -euo pipefail

kit_ref="${VSCCC_KIT:-ghcr.io/harindaka/sbx-vscode-commandcode:0.1.3}"
default_name="command-code-agent"
fallback_folder="/home/agent/workspace"

cmd="${1:-}"
shift || true
name="${1:-$default_name}"
workspace="${2:-$PWD}"

exists() {
    sbx ls -q | grep -qxF "$name"
}

# Read the workspace path the kit linked /home/agent/workspace to. It equals
# the host path on Linux/macOS bind mounts, so VS Code opens the real folder.
sandbox_folder() {
    sbx exec -- "$1" readlink -f /home/agent/workspace 2>/dev/null || true
}

open_vscode() {
    local host="$1" folder="$2"
    if ! command -v code >/dev/null 2>&1; then
        echo "vsccc.sh: the 'code' CLI is not on PATH" >&2
        echo "vsccc.sh: in VS Code, run 'Shell Command: Install code command in PATH'" >&2
        exit 2
    fi
    exec code --remote "ssh-remote+$host" "$folder"
}

case "$cmd" in
    up)
        workspace="$(cd "$workspace" && pwd)"
        if exists; then
            echo "vsccc.sh: starting sandbox '$name' (workspace stays as created)"
            sbx run -d --name "$name"
            folder="$(sandbox_folder "$name")"
            folder="${folder:-$fallback_folder}"
        else
            echo "vsccc.sh: creating sandbox '$name' for $workspace"
            sbx run -d --name "$name" "$kit_ref" "$workspace"
            folder="$workspace"
        fi
        open_vscode "$name" "$folder"
        ;;
    down)
        sbx stop "$name"
        ;;
    rm)
        sbx rm --force "$name"
        ;;
    ls)
        sbx ls
        ;;
    *)
        sed -n '2,${/^#/!q;s/^# \{0,1\}//;p}' "${BASH_SOURCE[0]}"
        exit 2
        ;;
esac

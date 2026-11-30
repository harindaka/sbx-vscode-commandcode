#!/usr/bin/env bash
# Start, stop, or remove a sandbox from this kit for the current directory.
#
# Usage:
#   ./vsccc.sh up [--docker-base] [--local-kit PATH] [NAME] [WORKSPACE]
#   ./vsccc.sh down [NAME]
#   ./vsccc.sh rm [NAME]
#   ./vsccc.sh ls
#
# 'up' is idempotent: it creates the sandbox if needed, starts it if it is
# stopped, then connects VS Code Desktop with the sandbox's workspace open.
#
# Defaults: NAME=command-code-agent, WORKSPACE=$PWD,
#           KIT=ghcr.io/harindaka/sbx-vscode-commandcode:0.1.5
# Pass --local-kit PATH to run the kit from a local checkout instead of the
# registry. Pass --docker-base to 'up' to create the sandbox on the shell-docker
# base image (docker.io/sbx/shell-docker-image) instead of the default shell
# image. The base is fixed at creation, so it only applies to a new sandbox.
set -euo pipefail

kit_ref="ghcr.io/harindaka/sbx-vscode-commandcode:0.1.5"
default_name="command-code-agent"
fallback_folder="/home/agent/workspace"
shell_docker_image="docker.io/sbx/shell-docker-image:latest"

docker_base=0
positional=()
while [ "$#" -gt 0 ]; do
    case "$1" in
        --docker-base) docker_base=1 ;;
        --local-kit)
            [ "$#" -ge 2 ] || {
                echo "vsccc.sh: --local-kit needs a path to a local kit" >&2
                exit 2
            }
            kit_ref="$2"
            shift
            ;;
        --local-kit=*) kit_ref="${1#*=}" ;;
        *) positional+=("$1") ;;
    esac
    shift
done

cmd="${positional[0]:-}"
name="${positional[1]:-$default_name}"
workspace="${positional[2]:-$PWD}"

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
    # sbx setup ssh only configures Host *.sbx, so the sandbox name needs the suffix.
    # Workspace Trust is a client-side check, so it cannot be seeded from the kit.
    # This launch flag turns it off for the window we open, which skips the
    # "Do you trust the authors of this folder?" prompt.
    exec code --disable-workspace-trust --remote "ssh-remote+${host}.sbx" "$folder"
}

case "$cmd" in
    up)
        workspace="$(cd "$workspace" && pwd)"
        if exists; then
            if [ "$docker_base" = 1 ]; then
                echo "vsccc.sh: '$name' already exists; its base image stays as created" >&2
                echo "vsccc.sh: remove it with './vsccc.sh rm $name' to switch bases" >&2
            fi
            echo "vsccc.sh: starting sandbox '$name' (workspace stays as created)"
            sbx run -d --name "$name"
            folder="$(sandbox_folder "$name")"
            folder="${folder:-$fallback_folder}"
        else
            echo "vsccc.sh: creating sandbox '$name' for $workspace"
            kit_args=()
            if [ "$docker_base" = 1 ]; then
                kit_args+=(--kit-arg "baseImage=$shell_docker_image")
            fi
            sbx run -d --name "$name" "$kit_ref" "$workspace" ${kit_args[@]+"${kit_args[@]}"}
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

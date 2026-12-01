#!/usr/bin/env bash
# Start, stop, or remove a sandbox from this kit for the current directory.
#
# Usage:
#   ./vsccc.sh up [--docker-base] [--local-kit PATH] [NAME] [WORKSPACE]
#   ./vsccc.sh down [NAME]
#   ./vsccc.sh rm [NAME]
#   ./vsccc.sh ls
#
# 'up' is idempotent: one launch creates the sandbox or attaches to it (and
# starts it if it is stopped), then connects VS Code Desktop with the sandbox's
# workspace open.
#
# Defaults: NAME=command-code-agent, WORKSPACE=$PWD,
#           KIT=ghcr.io/harindaka/sbx-vscode-commandcode:0.1.7
# Pass --local-kit PATH to run the kit from a local checkout instead of the
# registry. Pass --docker-base to 'up' to create the sandbox on the shell-docker
# base image (docker.io/sbx/shell-docker-image) instead of the default shell
# image. Both only apply at creation: 'up' fails if the named sandbox already
# exists, since attaching cannot change them.
set -euo pipefail

kit_ref="ghcr.io/harindaka/sbx-vscode-commandcode:0.1.7"
default_name="command-code-agent"
fallback_folder="/home/agent/workspace"
shell_docker_image="docker.io/sbx/shell-docker-image:latest"

docker_base=0
local_kit=0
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
            local_kit=1
            shift
            ;;
        --local-kit=*)
            kit_ref="${1#*=}"
            local_kit=1
            ;;
        *) positional+=("$1") ;;
    esac
    shift
done

cmd="${positional[0]:-}"
name="${positional[1]:-$default_name}"
workspace="${positional[2]:-$PWD}"

# Read the workspace path the kit linked /home/agent/workspace to. It equals
# the host path on Linux/macOS bind mounts, so VS Code opens the real folder.
sandbox_folder() {
    sbx exec -- "$1" readlink -f /home/agent/workspace 2>/dev/null || true
}

sandbox_exists() {
    sbx ls -q | grep -qxF -- "$1"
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
    up|down|rm|ls)
        if ! command -v sbx >/dev/null 2>&1; then
            echo "vsccc.sh: the 'sbx' CLI is not on PATH" >&2
            echo "vsccc.sh: install Docker Sandboxes, then sign in with 'sbx login'" >&2
            echo "vsccc.sh: see the Prerequisites section of the README for details" >&2
            exit 2
        fi
        ;;
esac

case "$cmd" in
    up)
        # --local-kit and --docker-base only take effect when the sandbox is
        # created. Attaching cannot apply them, so fail instead of ignoring them.
        if sandbox_exists "$name"; then
            create_only=()
            [ "$local_kit" = 1 ] && create_only+=(--local-kit)
            [ "$docker_base" = 1 ] && create_only+=(--docker-base)
            if [ "${#create_only[@]}" -gt 0 ]; then
                verb=apply
                [ "${#create_only[@]}" -eq 1 ] && verb=applies
                echo "vsccc.sh: '$name' already exists; ${create_only[*]} only $verb when the sandbox is created" >&2
                echo "vsccc.sh: remove it with './vsccc.sh rm $name' to recreate it" >&2
                exit 1
            fi
        fi
        workspace="$(cd "$workspace" && pwd)"
        kit_args=()
        if [ "$docker_base" = 1 ]; then
            kit_args+=(--kit-arg "baseImage=$shell_docker_image")
        fi
        # One launch creates the sandbox or attaches to it. Running from the
        # requested workspace mounts it on create; an existing sandbox keeps the
        # workspace it was created with, so reconnect works from any directory
        # (sbx rejects a new workspace path on attach).
        cd "$workspace"
        sbx run -d --name "$name" "$kit_ref" ${kit_args[@]+"${kit_args[@]}"}
        folder="$(sandbox_folder "$name")"
        folder="${folder:-$fallback_folder}"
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
        sed -n '1d
/^#/!q
s/^#//
s/^ //
p' "${BASH_SOURCE[0]}"
        exit 2
        ;;
esac

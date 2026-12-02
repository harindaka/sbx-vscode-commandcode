#!/usr/bin/env bash
# Start, stop, or remove a sandbox from this kit for the current directory.
#
# Usage:
#   ./vsccc.sh up [--api-key] [--docker-base] [--local-kit PATH] [NAME] [WORKSPACE]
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
# Pass --api-key to 'up' to store the Command Code API key and authorize a new
# sandbox to use it, or to rotate the key when the named sandbox already exists
# (the proxy re-reads the stored key per request, so rotation needs no restart).
# The key is kept on the host and injected into requests by the sbx proxy, so
# processes inside the sandbox can never read it.
set -euo pipefail

kit_ref="ghcr.io/harindaka/sbx-vscode-commandcode:0.1.7"
default_name="command-code-agent"
fallback_folder="/home/agent/workspace"
shell_docker_image="docker.io/sbx/shell-docker-image:latest"

docker_base=0
local_kit=0
api_key=0
positional=()
while [ "$#" -gt 0 ]; do
    case "$1" in
        --api-key) api_key=1 ;;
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

secret_stored() {
    sbx secret ls --service commandcode --json 2>/dev/null \
        | grep -q '"name"[[:space:]]*:[[:space:]]*"commandcode"'
}

# sbx stores credential approvals in credentials.yaml. There is no non-interactive
# sbx command to add one, so append the commandcode binding ourselves, keeping
# any bindings already in the file. Path mirrors sbx's own resolution: an
# absolute $XDG_CONFIG_HOME, then the home directory, then %APPDATA% on Windows.
credentials_file() {
    if [ -n "${XDG_CONFIG_HOME:-}" ] && [ "${XDG_CONFIG_HOME#/}" != "$XDG_CONFIG_HOME" ]; then
        printf '%s/sbx/credentials.yaml\n' "$XDG_CONFIG_HOME"
    elif [ -n "${HOME:-}" ]; then
        printf '%s/.config/sbx/credentials.yaml\n' "$HOME"
    elif [ -n "${APPDATA:-}" ]; then
        printf '%s/sbx/credentials.yaml\n' "$APPDATA"
    else
        return 1
    fi
}

binding_present() {
    local file
    file="$(credentials_file)" || return 1
    [ -f "$file" ] || return 1
    grep -qE '^[[:space:]]+commandcode:[[:space:]]*$' "$file" &&
        grep -q 'api\.commandcode\.ai' "$file"
}

# Authorize the commandcode credential for api.commandcode.ai. Idempotent; keeps
# existing bindings. Called only by 'up --api-key'.
add_binding() {
    local file
    file="$(credentials_file)" || {
        echo "vsccc.sh: cannot locate a config directory for sbx credentials.yaml" >&2
        return 1
    }
    mkdir -p -- "$(dirname -- "$file")"
    if [ ! -s "$file" ]; then
        cat > "$file" <<'EOF'
bindings:
    commandcode:
        apiKey:
            domains:
                - api.commandcode.ai
EOF
        return 0
    fi
    grep -qE '^[[:space:]]+commandcode:[[:space:]]*$' "$file" && return 0
    local tmp
    tmp="$(mktemp)"
    if grep -qE '^bindings:[[:space:]]*\{\}[[:space:]]*$' "$file"; then
        awk '
            /^bindings:[[:space:]]*\{\}[[:space:]]*$/ {
                print "bindings:"
                print "    commandcode:"
                print "        apiKey:"
                print "            domains:"
                print "                - api.commandcode.ai"
                next
            }
            { print }
        ' "$file" > "$tmp"
    elif grep -qE '^bindings:[[:space:]]*$' "$file"; then
        local indent p1 p2 p3 p4
        indent="$(awk '
            /^bindings:[[:space:]]*$/ { inb=1; next }
            inb && /^[[:space:]]+[^[:space:]]/ { match($0, /^[[:space:]]+/); print RLENGTH; exit }
        ' "$file")"
        [ -n "$indent" ] || indent=4
        p1="$(printf '%*s' "$indent" '')"
        p2="$(printf '%*s' "$((indent * 2))" '')"
        p3="$(printf '%*s' "$((indent * 3))" '')"
        p4="$(printf '%*s' "$((indent * 4))" '')"
        awk -v p1="$p1" -v p2="$p2" -v p3="$p3" -v p4="$p4" '
            { print }
            /^bindings:[[:space:]]*$/ && !done {
                print p1 "commandcode:"
                print p2 "apiKey:"
                print p3 "domains:"
                print p4 "- api.commandcode.ai"
                done=1
            }
        ' "$file" > "$tmp"
    else
        {
            printf '\n'
            printf 'bindings:\n'
            printf '    commandcode:\n'
            printf '        apiKey:\n'
            printf '            domains:\n'
            printf '                - api.commandcode.ai\n'
        } >> "$file"
        return 0
    fi
    cat "$tmp" > "$file"
    rm -f "$tmp"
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
        if [ "$api_key" = 1 ]; then
            # 'up --api-key' on an existing sandbox rotates the key: the proxy
            # re-reads the stored secret on every request, so a new key takes
            # effect immediately without restarting or recreating the sandbox.
            if sandbox_exists "$name"; then
                if [ ! -t 0 ]; then
                    echo "vsccc.sh: --api-key needs a terminal to read the new key" >&2
                    echo "vsccc.sh: or update it with 'sbx secret set commandcode --force'" >&2
                    exit 2
                fi
                sbx secret set commandcode --force
                echo "vsccc.sh: rotated the Command Code API key for '$name'"
                exit 0
            fi
            # New sandbox: reuse a stored key instead of asking again; only
            # prompt when none is present, and never store the empty value a
            # closed stdin yields.
            if ! secret_stored; then
                if [ ! -t 0 ]; then
                    echo "vsccc.sh: no Command Code API key is stored" >&2
                    echo "vsccc.sh: run './vsccc.sh up --api-key' from a terminal to enter it" >&2
                    echo "vsccc.sh: or store it with 'sbx secret set commandcode'" >&2
                    exit 2
                fi
                sbx secret set commandcode
            fi
            add_binding || exit 1
        fi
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
        else
            # The API key is the only way in: the browser sign-in flow is not
            # provisioned, so a sandbox created without it cannot authenticate.
            if ! secret_stored || ! binding_present; then
                echo "vsccc.sh: the Command Code API key is not configured" >&2
                echo "vsccc.sh: run './vsccc.sh up --api-key' to store it and authorize it" >&2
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

#!/usr/bin/env bash
# Start, stop, or remove a sandbox from this kit for the current directory.
#
# Usage:
#   vsccc up [--api-key] [--docker-base] [--local-kit PATH] [NAME] [WORKSPACE]
#   vsccc open [DIR]                    # open DIR in a sandbox named after it
#   vsccc down [NAME]
#   vsccc rm [NAME]
#   vsccc ls
#   vsccc install [--from URL]          # add "Open in VSCCC Sandbox" to the file explorer
#   vsccc uninstall                     # remove it again
#
# 'up' is idempotent: one launch creates the sandbox or attaches to it (and
# starts it if it is stopped), then connects VS Code Desktop with the sandbox's
# workspace open. 'up' also allows the kit's registry publisher in sbx: when
# kit.allowedSources does not cover it, the publisher prefix (for this kit,
# ghcr.io/harindaka/) is added without touching the other entries. Before
# connecting it runs 'sbx setup ssh', which writes the Host *.sbx entry Remote -
# SSH resolves the sandbox through; that entry is a prerequisite, not a manual
# one-time step.
#
# Defaults: NAME=command-code-agent, WORKSPACE=$PWD,
#           KIT=ghcr.io/harindaka/sbx-vscode-commandcode:0.2.5
# Pass --local-kit PATH to run the kit from a local checkout instead of the
# registry. Pass --docker-base to 'up' to create the sandbox on the shell-docker
# base image (docker.io/sbx/shell-docker-image) instead of the default shell
# image. Both only apply at creation: 'up' fails if the named sandbox already
# exists, since attaching cannot change them.
# 'up' reuses a stored Command Code API key, prompting for it the first time so
# the sandbox can always authenticate. Pass --api-key to supply a new key and
# overwrite the stored one: on a new sandbox it is stored and authorized, and on
# an existing sandbox it rotates the key (the proxy re-reads the stored key per
# request, so rotation needs no restart). The key is kept on the host and
# injected into requests by the sbx proxy, so processes inside the sandbox can
# never read it.
set -euo pipefail

kit_ref="ghcr.io/harindaka/sbx-vscode-commandcode:0.2.5"
default_name="command-code-agent"
fallback_folder="/home/agent/workspace"
shell_docker_image="docker.io/sbx/shell-docker-image:latest"

docker_base=0
local_kit=0
api_key=0
from_url=""
positional=()
while [ "$#" -gt 0 ]; do
    case "$1" in
        --api-key) api_key=1 ;;
        --docker-base) docker_base=1 ;;
        --from)
            [ "$#" -ge 2 ] || {
                echo "vsccc: --from needs a URL" >&2
                exit 2
            }
            from_url="$2"
            shift
            ;;
        --from=*) from_url="${1#*=}" ;;
        --local-kit)
            [ "$#" -ge 2 ] || {
                echo "vsccc: --local-kit needs a path to a local kit" >&2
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

# Read the API key from the terminal ourselves rather than letting 'sbx secret
# set' prompt, because an empty entry at its prompt still overwrites the stored
# key with an empty value. Always overwrite: '--api-key' means "use this key".
store_api_key() {
    local key err
    printf 'Command Code API key: ' >&2
    IFS= read -rs key || true
    printf '\n' >&2
    # Drop stray whitespace/newlines pasted along with the key.
    key="$(printf '%s' "$key" | tr -d '\r\n' | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')"
    if [ -z "$key" ]; then
        echo "vsccc: no key entered; the stored key is unchanged" >&2
        return 1
    fi
    # 'sbx secret set' prints its own prompt and status to stderr even when the
    # value arrives on stdin, so capture that and only surface it on failure.
    if ! err="$(printf '%s' "$key" | sbx secret set commandcode --force 2>&1 >/dev/null)"; then
        [ -n "$err" ] && printf '%s\n' "$err" >&2
        return 1
    fi
    echo "vsccc: stored the Command Code API key" >&2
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
        echo "vsccc: cannot locate a config directory for sbx credentials.yaml" >&2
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

# Registry publisher prefix a kit reference is fetched from, e.g.
# 'ghcr.io/harindaka/' for 'ghcr.io/harindaka/kit:1.2.3'. Prints nothing for a
# local path or a reference sbx does not resolve through kit.allowedSources.
kit_source_prefix() {
    local ref registry path
    ref="${1%%@*}"
    case "$ref" in
        /*|./*|../*|~*|*\\*|file://*|oci://*|[A-Za-z]:*) return 0 ;;
    esac
    case "$ref" in
        */*) ;;
        *) return 0 ;;
    esac
    registry="${ref%%/*}"
    case "$registry" in
        *.*|*:*|localhost) ;;
        *) return 0 ;;
    esac
    path="${ref#*/}"
    case "$path" in
        */*) printf '%s/%s/\n' "$registry" "${path%%/*}" ;;
        *) printf '%s/\n' "$registry" ;;
    esac
}

# kit.allowedSources entries, one per line. Fails when the setting cannot be read.
allowed_sources() {
    local value
    value="$(sbx settings get kit.allowedSources 2>/dev/null)" || return 1
    printf '%s' "$value" | tr -d '\n' \
        | sed 's/^[[:space:]]*\[//; s/\][[:space:]]*$//' \
        | tr ',' '\n' \
        | sed 's/^[[:space:]]*"//; s/"[[:space:]]*$//' \
        | sed 's/^[[:space:]]*//; s/[[:space:]]*$//' \
        | sed '/^$/d'
}

# Add the kit's registry publisher prefix to kit.allowedSources when it is
# missing, so 'sbx run' does not refuse to resolve the kit. Idempotent; keeps
# any existing policy, including a '*' wildcard, and existing entries.
ensure_allowed_source() {
    local ref prefix entries entry json sep set_out
    ref="$1"
    prefix="$(kit_source_prefix "$ref")"
    [ -n "$prefix" ] || return 0
    entries="$(allowed_sources)" || return 0
    while IFS= read -r entry; do
        [ -n "$entry" ] || continue
        if [ "$entry" = '*' ]; then
            return 0
        fi
        case "$ref" in
            "$entry"*) return 0 ;;
        esac
    done <<EOF
$entries
EOF
    json=""
    sep=""
    while IFS= read -r entry; do
        [ -n "$entry" ] || continue
        json="$json$sep\"$entry\""
        sep=","
    done <<EOF
$entries
EOF
    json="[${json}${sep}\"${prefix}\"]"
    if set_out="$(sbx settings set kit.allowedSources "$json" 2>&1)"; then
        echo "vsccc: added $prefix to kit.allowedSources" >&2
    else
        echo "vsccc: could not add $prefix to kit.allowedSources" >&2
        echo "vsccc: an administrator policy may forbid it; 'sbx run' reports if the kit cannot be resolved" >&2
        [ -z "$set_out" ] || printf '%s\n' "$set_out" >&2
    fi
    return 0
}

# 'sbx setup ssh' writes the Host *.sbx entry Remote - SSH resolves the sandbox
# through. It is idempotent, so run it on every launch: without the entry the
# sandbox name does not resolve, VS Code cannot detect the remote platform, and
# it prompts "select the platform of the remote host" instead of connecting.
ensure_ssh_config() {
    local out
    if ! out="$(sbx setup ssh 2>&1)"; then
        [ -n "$out" ] && printf '%s\n' "$out" >&2
        echo "vsccc: 'sbx setup ssh' failed; VS Code could not resolve the sandbox host" >&2
        echo "vsccc: run it yourself to see the error: sbx setup ssh" >&2
        return 1
    fi
}

open_vscode() {
    local host="$1" folder="$2"
    if ! command -v code >/dev/null 2>&1; then
        echo "vsccc: the 'code' CLI is not on PATH" >&2
        echo "vsccc: in VS Code, run 'Shell Command: Install code command in PATH'" >&2
        exit 2
    fi
    ensure_ssh_config || exit 1
    # sbx setup ssh only configures Host *.sbx, so the sandbox name needs the suffix.
    # Workspace Trust is a client-side check, so it cannot be seeded from the kit.
    # This launch flag turns it off for the window we open, which skips the
    # "Do you trust the authors of this folder?" prompt.
    exec code --disable-workspace-trust --remote "ssh-remote+${host}.sbx" "$folder"
}

# Directory holding the installed copy of this script and the menu launcher.
data_dir() {
    if [ -n "${XDG_DATA_HOME:-}" ] && [ "${XDG_DATA_HOME#/}" != "$XDG_DATA_HOME" ]; then
        printf '%s/vsccc\n' "$XDG_DATA_HOME"
    else
        printf '%s/.local/share/vsccc\n' "$HOME"
    fi
}

# Sandbox name for a directory: 'vsccc-<slug>-<hash>'. The hash keeps projects
# that share a basename in different parents apart, so the menu entry always
# reopens the folder that was clicked and never someone else's sandbox.
sandbox_name() {
    local dir slug hash
    dir="$(cd -- "$1" 2>/dev/null && pwd -P)" || return 1
    slug="$(printf '%s' "${dir##*/}" | tr '[:upper:]' '[:lower:]' \
        | sed 's/[^a-z0-9][^a-z0-9]*/-/g; s/^-*//; s/-*$//' | cut -c1-24)"
    [ -n "$slug" ] || slug=workspace
    hash="$(printf '%s' "$dir" | cksum | awk '{ printf "%06d", $1 % 1000000 }')"
    printf 'vsccc-%s-%s\n' "$slug" "$hash"
}

# The generated launcher runs the installed helper with its own directory as the
# target, chosen either from the file manager's selection or the folder the menu
# was opened in. It opens a terminal first because the first 'up' prompts for the
# Command Code API key.
write_launcher() {
    local dest="$1" os="$2"
    if [ "$os" = Darwin ]; then
        cat > "$dest" <<'LAUNCHER'
#!/usr/bin/env bash
# Generated by 'vsccc install'. Opens a folder in a sandbox from Finder.
set -u
PATH="/usr/local/bin:/opt/homebrew/bin:$HOME/.local/bin:$PATH"
here="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"

target="${1:-}"
[ -n "$target" ] || exit 1
[ -d "$target" ] || target="$(dirname -- "$target")"

cmd="$(printf '%q ' "$here/vsccc.sh" open "$target")"
osascript - "$cmd" <<'APPLESCRIPT'
on run argv
    tell application "Terminal"
        activate
        do script (item 1 of argv)
    end tell
end run
APPLESCRIPT
LAUNCHER
    else
        cat > "$dest" <<'LAUNCHER'
#!/usr/bin/env bash
# Generated by 'vsccc install'. Opens a folder in a sandbox from the file
# manager's context menu, in a terminal so the API key prompt can be answered.
set -u
PATH="/usr/local/bin:$HOME/.local/bin:$PATH"
here="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"

target="${1:-}"
[ -n "$target" ] || exit 1
[ -d "$target" ] || target="$(dirname -- "$target")"

cmd="$(printf '%q ' "$here/vsccc.sh" open "$target")"

term=""
for candidate in ${TERMINAL:-} x-terminal-emulator gnome-terminal kgx konsole \
    xfce4-terminal mate-terminal tilix lxterminal kitty alacritty wezterm foot xterm; do
    [ -n "$candidate" ] || continue
    if command -v -- "$candidate" >/dev/null 2>&1; then
        term="$candidate"
        break
    fi
done

if [ -z "$term" ]; then
    if command -v notify-send >/dev/null 2>&1; then
        notify-send "VSCCC" "No terminal emulator found; run '$here/vsccc.sh open $target' in a terminal."
    fi
    exit 1
fi

case "${term##*/}" in
    gnome-terminal|kgx) exec "$term" -- /bin/bash -lc "$cmd" ;;
    wezterm) exec "$term" start -- /bin/bash -lc "$cmd" ;;
    *) exec "$term" -e /bin/bash -lc "$cmd" ;;
esac
LAUNCHER
    fi
    chmod +x "$dest"
}

# Expand __LAUNCHER__ in a template on stdin, escaping characters that are
# special to sed's replacement text so an unusual $HOME cannot corrupt it.
expand_launcher() {
    local escaped
    escaped="$(printf '%s' "$1" | sed 's/[\\&|]/\\&/g')"
    sed "s|__LAUNCHER__|$escaped|g"
}

# Nautilus, Nemo, and Caja read the same protocol: a script in their scripts
# directory shows up in the context menu and gets the selection as arguments.
write_file_manager_script() {
    local dir="$1" launcher="$2"
    mkdir -p -- "$dir"
    expand_launcher "$launcher" > "$dir/Open in VSCCC Sandbox" <<'SCRIPT'
#!/usr/bin/env bash
# Generated by 'vsccc install'. 'Scripts' entry in the context menu.
set -u
target="${1:-}"
if [ -z "$target" ] && [ -n "${NAUTILUS_SCRIPT_CURRENT_URI:-}" ]; then
    uri="${NAUTILUS_SCRIPT_CURRENT_URI#file://}"
    printf -v target '%b' "${uri//%/\\x}"
fi
exec "__LAUNCHER__" "$target"
SCRIPT
    chmod +x "$dir/Open in VSCCC Sandbox"
}

write_dolphin_menu() {
    local dir="$1" launcher="$2"
    mkdir -p -- "$dir"
    expand_launcher "$launcher" > "$dir/vsccc-sandbox.desktop" <<'MENU'
[Desktop Entry]
Type=Service
Name=VSCCC
MimeType=inode/directory;
Actions=open-in-sandbox;
X-KDE-ServiceTypes=KonqPopupMenu/Plugin
X-KDE-Priority=TopLevel

[Desktop Action open-in-sandbox]
Name=Open in VSCCC Sandbox
Icon=utilities-terminal
Exec="__LAUNCHER__" %f
MENU
    # KService ignores a servicemenu .desktop that is not executable unless it
    # is owned by root, surfacing "You are not authorised to execute this file"
    # in Dolphin when the entry is clicked.
    chmod +x "$dir/vsccc-sandbox.desktop"
}

install_linux_menu() {
    local data="$1" entry mgr dir found=0
    local launcher="$data/open-in-sandbox.sh"
    write_launcher "$launcher" Linux
    for entry in "nautilus:$HOME/.local/share/nautilus/scripts" \
                 "nemo:$HOME/.local/share/nemo/scripts" \
                 "caja:$HOME/.config/caja/scripts"; do
        mgr="${entry%%:*}"
        dir="${entry#*:}"
        if command -v -- "$mgr" >/dev/null 2>&1; then
            write_file_manager_script "$dir" "$launcher"
            echo "vsccc: added the context-menu script for $mgr in $dir"
            found=1
        fi
    done
    if command -v dolphin >/dev/null 2>&1; then
        write_dolphin_menu "$HOME/.local/share/kio/servicemenus" "$launcher"
        write_dolphin_menu "$HOME/.local/share/kservices5/ServiceMenus" "$launcher"
        echo "vsccc: added the context menu for dolphin"
        found=1
    fi
    if [ "$found" = 0 ]; then
        echo "vsccc: no supported file manager found (nautilus, nemo, caja, dolphin)" >&2
        echo "vsccc: the menu entry was not installed" >&2
        return 1
    fi
    echo "vsccc: restart the file manager to pick up the menu entry" >&2
}

write_macos_service() {
    local services="$HOME/Library/Services"
    local bundle="$services/Open in VSCCC Sandbox.workflow"
    local launcher="$1"
    mkdir -p -- "$bundle/Contents"
    cat > "$bundle/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleIdentifier</key>
	<string>local.vsccc.open-in-sandbox</string>
	<key>CFBundleName</key>
	<string>Open in VSCCC Sandbox</string>
	<key>CFBundlePackageType</key>
	<string>????</string>
	<key>CFBundleShortVersionString</key>
	<string>1.0</string>
</dict>
</plist>
PLIST
    cat > "$bundle/Contents/document.wflow" <<WFLOG
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>AMApplicationBuild</key>
	<string>521</string>
	<key>AMApplicationVersion</key>
	<string>2.10</string>
	<key>AMDocumentVersion</key>
	<string>2</string>
	<key>actions</key>
	<array>
		<dict>
			<key>action</key>
			<dict>
				<key>AMAccepts</key>
				<dict>
					<key>Container</key>
					<string>CommaSeparatedList</string>
					<key>Optional</key>
					<true/>
					<key>Types</key>
					<array>
						<string>com.apple.cocoa.string</string>
					</array>
				</dict>
				<key>AMActionVersion</key>
				<string>2.0.3</string>
				<key>AMApplication</key>
				<array>
					<string>Automator</string>
				</array>
				<key>AMParameterProperties</key>
				<dict>
					<key>COMMAND_STRING</key>
					<dict/>
					<key>CheckedForUserDefaultShell</key>
					<dict/>
					<key>inputMethod</key>
					<dict/>
					<key>shell</key>
					<dict/>
					<key>source</key>
					<dict/>
				</dict>
				<key>AMProvides</key>
				<dict>
					<key>Container</key>
					<string>CommaSeparatedList</string>
					<key>Types</key>
					<array>
						<string>com.apple.cocoa.string</string>
					</array>
				</dict>
				<key>ActionBundlePath</key>
				<string>/System/Library/Automator/Run Shell Script.action</string>
				<key>ActionName</key>
				<string>Run Shell Script</string>
				<key>ActionParameters</key>
				<dict>
					<key>COMMAND_STRING</key>
					<string>/bin/bash '$launcher'</string>
					<key>CheckedForUserDefaultShell</key>
					<true/>
					<key>inputMethod</key>
					<integer>1</integer>
					<key>shell</key>
					<string>/bin/bash</string>
					<key>source</key>
					<string></string>
				</dict>
				<key>BundleIdentifier</key>
				<string>com.apple.RunShellScript</string>
				<key>CFBundleVersion</key>
				<string>2.0.3</string>
				<key>CanShowSelectedItemsWhenRun</key>
				<false/>
				<key>CanShowWhenRun</key>
				<true/>
				<key>Category</key>
				<array>
					<string>AMCategoryUtilities</string>
				</array>
				<key>Class Name</key>
				<string>RunShellScriptAction</string>
				<key>Description</key>
				<string>Opens the selected folder in a VS Code sandbox.</string>
				<key>InputUUID</key>
				<string>4E9A3C1E-4C1E-4B1E-9C1E-000000000001</string>
				<key>Keywords</key>
				<array/>
				<key>OutputUUID</key>
				<string>4E9A3C1E-4C1E-4B1E-9C1E-000000000002</string>
				<key>UUID</key>
				<string>4E9A3C1E-4C1E-4B1E-9C1E-000000000003</string>
				<key>UnlocalizedApplications</key>
				<array/>
				<key>isViewVisible</key>
				<integer>1</integer>
				<key>location</key>
				<string>4E9A3C1E-4C1E-4B1E-9C1E-000000000000</string>
				<key>nibPath</key>
				<string>/System/Library/Automator/Run Shell Script.action/Contents/Resources/Base.lproj/main.nib</string>
			</dict>
			<key>isViewVisible</key>
			<integer>1</integer>
		</dict>
	</array>
	<key>connectors</key>
	<dict/>
	<key>workflowMetaData</key>
	<dict>
		<key>applicationBundleIDsByPath</key>
		<dict/>
		<key>applicationPaths</key>
		<array/>
		<key>inputTypeIdentifier</key>
		<string>AMWorkflowInputTypeFolder</string>
		<key>outputTypeIdentifier</key>
		<string>AMWorkflowOutputTypeNothing</string>
		<key>presentationMode</key>
		<integer>0</integer>
		<key>processesInput</key>
		<false/>
		<key>serviceApplicationBundleID</key>
		<string>com.apple.finder</string>
		<key>serviceApplicationPath</key>
		<string>/System/Library/CoreServices/Finder.app</string>
		<key>serviceInputTypeIdentifier</key>
		<string>AMWorkflowInputTypeFolder</string>
		<key>serviceOutputTypeIdentifier</key>
		<string>AMWorkflowOutputTypeNothing</string>
		<key>serviceProcessesInput</key>
		<integer>0</integer>
		<key>systemImageName</key>
		<string>NSActionTemplate</string>
		<key>useAutomaticInputType</key>
		<false/>
		<key>workflowTypeIdentifier</key>
		<string>com.apple.Automator.servicesMenu</string>
	</dict>
</dict>
</plist>
WFLOG
    # Older macOS caches the Services database; flush it when the tool exists.
    if [ -x /System/Library/CoreServices/pbs ]; then
        /System/Library/CoreServices/pbs -flush 2>/dev/null || true
    fi
    echo "vsccc: installed the Finder Quick Action 'Open in VSCCC Sandbox'"
}

# URL the helper is published at, for this kit version.
release_url() {
    local version="${kit_ref##*:}"
    case "$version" in
        [0-9]*.[0-9]*.[0-9]*) ;;
        *)
            echo "vsccc: cannot derive a release URL from '$kit_ref'" >&2
            echo "vsccc: pass --from URL" >&2
            return 1
            ;;
    esac
    printf 'https://github.com/harindaka/sbx-vscode-commandcode/releases/download/v%s/vsccc.sh\n' "$version"
}

# Where a 'vsccc' command goes so it can be run from any directory. Prefers
# $XDG_BIN_HOME, else ~/.local/bin, which most distributions put on PATH.
path_link() {
    if [ -n "${XDG_BIN_HOME:-}" ] && [ "${XDG_BIN_HOME#/}" != "$XDG_BIN_HOME" ]; then
        printf '%s/vsccc\n' "$XDG_BIN_HOME"
    else
        printf '%s/.local/bin/vsccc\n' "$HOME"
    fi
}

install_path_link() {
    local data="$1" link dir
    link="$(path_link)"
    dir="$(dirname -- "$link")"
    mkdir -p -- "$dir"
    if [ -e "$link" ] && [ ! -L "$link" ]; then
        echo "vsccc: $link is a regular file; leaving it alone" >&2
        return 0
    fi
    if [ -L "$link" ] && [ "$(readlink -- "$link" 2>/dev/null)" != "$data/vsccc.sh" ]; then
        echo "vsccc: $link points elsewhere; leaving it alone" >&2
        return 0
    fi
    ln -sfn "$data/vsccc.sh" "$link"
    echo "vsccc: linked $link -> $data/vsccc.sh"
    case ":${PATH:-}:" in
        *":$dir:"*) ;;
        *) echo "vsccc: $dir is not on PATH; add it to your shell profile to run 'vsccc' from anywhere" >&2 ;;
    esac
}

remove_path_link() {
    local data="$1" link
    link="$(path_link)"
    [ -L "$link" ] || return 0
    # Only remove the link if it points at the copy this script installed.
    if [ "$(readlink -- "$link" 2>/dev/null)" = "$data/vsccc.sh" ]; then
        rm -f -- "$link"
        echo "vsccc: removed $link"
    fi
}

install_menu() {
    local src="${BASH_SOURCE[0]:-}" data url tmp
    data="$(data_dir)"
    mkdir -p -- "$data"
    if [ -n "$src" ] && [ -f "$src" ]; then
        # Re-running install from the installed copy is how an update is applied
        # after a newer helper is downloaded, but copying the file onto itself
        # fails.
        if [ "$(cd -- "$(dirname -- "$src")" && pwd -P)/$(basename -- "$src")" != \
             "$(cd -- "$data" && pwd -P)/vsccc.sh" ]; then
            cp -f -- "$src" "$data/vsccc.sh"
        fi
    else
        # Piped through bash or curl, so there is no file on disk to copy: fetch
        # the script from the release instead, so a one-liner can install it.
        url="${from_url:-$(release_url)}" || return 1
        echo "vsccc: downloading $url" >&2
        tmp="$(mktemp)"
        if ! curl -fsSL --max-time 60 "$url" -o "$tmp"; then
            rm -f -- "$tmp"
            echo "vsccc: could not download $url" >&2
            echo "vsccc: download vsccc.sh and run it, or pass --from URL" >&2
            return 1
        fi
        if ! grep -q 'install_menu' "$tmp" || ! bash -n "$tmp" 2>/dev/null; then
            rm -f -- "$tmp"
            echo "vsccc: $url does not look like a vsccc.sh script" >&2
            return 1
        fi
        cp -f -- "$tmp" "$data/vsccc.sh"
        rm -f -- "$tmp"
    fi
    chmod +x "$data/vsccc.sh"
    install_path_link "$data"
    case "$(uname -s)" in
        Darwin) write_launcher "$data/open-in-sandbox.sh" Darwin
                write_macos_service "$data/open-in-sandbox.sh"
                echo "vsccc: Finder shows it under Quick Actions (or Services) after it refreshes" >&2 ;;
        *) install_linux_menu "$data" ;;
    esac
}

uninstall_menu() {
    local data entry dir
    data="$(data_dir)"
    for entry in "nautilus:$HOME/.local/share/nautilus/scripts" \
                 "nemo:$HOME/.local/share/nemo/scripts" \
                 "caja:$HOME/.config/caja/scripts"; do
        dir="${entry#*:}"
        if [ -e "$dir/Open in VSCCC Sandbox" ]; then
            rm -f -- "$dir/Open in VSCCC Sandbox"
            echo "vsccc: removed the context-menu script from $dir"
        fi
    done
    for dir in "$HOME/.local/share/kio/servicemenus" \
               "$HOME/.local/share/kservices5/ServiceMenus"; do
        if [ -e "$dir/vsccc-sandbox.desktop" ]; then
            rm -f -- "$dir/vsccc-sandbox.desktop"
            echo "vsccc: removed the context menu from $dir"
        fi
    done
    dir="$HOME/Library/Services/Open in VSCCC Sandbox.workflow"
    if [ -e "$dir" ]; then
        rm -rf -- "$dir"
        echo "vsccc: removed the Finder Quick Action"
    fi
    remove_path_link "$data"
    if [ -d "$data" ]; then
        rm -rf -- "$data"
        echo "vsccc: removed $data"
    fi
    echo "vsccc: restart the file manager to drop the menu entry" >&2
}

# 'open DIR' behaves like 'up NAME WORKSPACE', with NAME derived from the folder.
if [ "$cmd" = open ]; then
    workspace="${positional[1]:-$PWD}"
    if [ ! -d "$workspace" ]; then
        echo "vsccc: not a directory: $workspace" >&2
        exit 2
    fi
    name="$(sandbox_name "$workspace")" || {
        echo "vsccc: cannot resolve $workspace" >&2
        exit 2
    }
    cmd=up
fi

case "$cmd" in
    up|down|rm|ls)
        if ! command -v sbx >/dev/null 2>&1; then
            echo "vsccc: the 'sbx' CLI is not on PATH" >&2
            echo "vsccc: install Docker Sandboxes, then sign in with 'sbx login'" >&2
            echo "vsccc: see the Prerequisites section of the README for details" >&2
            exit 2
        fi
        ;;
esac

case "$cmd" in
    up)
        # --api-key means "here is a new key": always take the one supplied now
        # and overwrite the stored value, for creation or rotation. A bare 'up'
        # reuses a stored key, and prompts only when none is configured yet.
        need_key=0
        if [ "$api_key" = 1 ]; then
            need_key=1
        elif ! secret_stored; then
            need_key=1
        fi
        if [ "$need_key" = 1 ]; then
            if [ ! -t 0 ]; then
                if [ "$api_key" = 1 ]; then
                    echo "vsccc: --api-key needs a terminal to read the key" >&2
                    echo "vsccc: or store it with 'sbx secret set commandcode --force'" >&2
                else
                    echo "vsccc: no Command Code API key is stored and no terminal is available to prompt" >&2
                    echo "vsccc: store it first with 'sbx secret set commandcode'" >&2
                fi
                exit 2
            fi
            store_api_key || exit 1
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
                echo "vsccc: '$name' already exists; ${create_only[*]} only $verb when the sandbox is created" >&2
                echo "vsccc: remove it with 'vsccc rm $name' to recreate it" >&2
                exit 1
            fi
            # The proxy re-reads the stored key on every request, so an update
            # applies to the running sandbox without a restart. Rotating is a
            # pure update, so stop here instead of relaunching VS Code.
            if [ "$api_key" = 1 ]; then
                echo "vsccc: rotated the Command Code API key for '$name'"
                exit 0
            fi
        else
            # Authorize the key. The approval lives in credentials.yaml and is
            # only read when the sandbox is created, so it must exist by now.
            if ! binding_present; then
                add_binding || exit 1
            fi
        fi
        # A local checkout is not governed by kit.allowedSources.
        if [ "$local_kit" = 0 ]; then
            ensure_allowed_source "$kit_ref"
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
    install)
        install_menu
        ;;
    uninstall)
        uninstall_menu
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

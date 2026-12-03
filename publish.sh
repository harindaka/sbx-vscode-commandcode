#!/usr/bin/env bash
# Publish this kit to an OCI registry with an automatic version bump, then
# create a GitHub release for the tag with the vsccc helper scripts attached so
# users can download them without cloning the repo.
#
# Usage:
#   ./publish.sh [patch|minor|major|X.Y.Z]
#
# Environment:
#   KIT_IMAGE     Registry reference without the tag
#                 (default: ghcr.io/harindaka/sbx-vscode-commandcode)
#   KIT_SIGN=1    Sign the pushed kit keylessly
#   DRY_RUN=1     Print the release plan and exit without changing anything
#   GH_TOKEN / GITHUB_TOKEN
#                 GitHub token for the release; defaults to the git credential
#                 helper for github.com (needs "Contents: write")
#   SKIP_RELEASE=1
#                 Publish the kit and tag without creating a GitHub release
#   RELEASE_ONLY=vX.Y.Z
#                 Only (re)create the GitHub release for an existing tag
#
# Requires a clean working tree, sbx login (or registry credentials), and a
# pushed/committed VERSION file.
set -euo pipefail

usage() {
    cat <<'EOF'
Publish this kit to an OCI registry with an automatic version bump, then create
a GitHub release for the tag with the vsccc helper scripts attached.

Usage:
  ./publish.sh [patch|minor|major|X.Y.Z]

Environment:
  KIT_IMAGE       Registry reference without the tag
                  (default: ghcr.io/harindaka/sbx-vscode-commandcode)
  KIT_SIGN=1      Sign the pushed kit keylessly
  DRY_RUN=1       Print the release plan and exit without changing anything
  GH_TOKEN,
  GITHUB_TOKEN    GitHub token for the release; defaults to the git credential
                  helper for github.com (needs "Contents: write")
  SKIP_RELEASE=1  Publish the kit and tag without creating a GitHub release
  RELEASE_ONLY    Only (re)create the GitHub release for an existing tag,
                  e.g. RELEASE_ONLY=v0.1.4 ./publish.sh
EOF
}

resolve_latest_extension() {
    local json version
    json="$(curl -fsSL --max-time 30 -X POST \
        'https://marketplace.visualstudio.com/_apis/public/gallery/extensionquery' \
        -H 'Content-Type: application/json' \
        -H 'Accept: application/json;api-version=7.2-preview.1' \
        --data '{"filters":[{"criteria":[{"filterType":7,"value":"commandcode.commandcode-vscode"}]}],"flags":914}')" || return 1
    version="$(printf '%s' "$json" \
        | grep -o '"versions":\[{"version":"[^"]*"' \
        | sed 's/.*"version":"//;s/"$//')"
    [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
    printf '%s\n' "$version"
}

registry_host() {
    local first="${1%%/*}"
    case "$first" in
        *.*|*:*|localhost) printf '%s\n' "$first" ;;
        *) printf 'docker.io\n' ;;
    esac
}

credential_helper() {
    local host="$1" config="$2" helper
    helper="$(sed -n "s/.*\"$host\"[[:space:]]*:[[:space:]]*\"\([^\"]*\)\".*/\1/p" "$config" | head -1)"
    [ -n "$helper" ] && { printf '%s\n' "$helper"; return; }
    sed -n 's/.*"credsStore"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$config" | head -1
}

ensure_registry_login() {
    local host="$1" config="${DOCKER_CONFIG:-$HOME/.docker}/config.json" helper
    [ -n "${DOCKER_AUTH_CONFIG:-}" ] && return 0
    if [ -f "$config" ]; then
        helper="$(credential_helper "$host" "$config")"
        if [ -n "$helper" ]; then
            if ! command -v "docker-credential-$helper" >/dev/null 2>&1; then
                echo "publish.sh: credential helper docker-credential-$helper is not on PATH" >&2
                return 1
            fi
            printf '%s' "$host" | "docker-credential-$helper" get >/dev/null 2>&1 && return 0
        else
            grep -qsF -e "\"$host\"" -e "\"https://$host\"" "$config" && return 0
        fi
    fi
    if ! command -v docker >/dev/null 2>&1; then
        echo "publish.sh: docker CLI not found; skipping login for $host" >&2
        return 0
    fi
    echo "publish.sh: not logged in to $host"
    docker login "$host"
}

github_repo() {
    local url repo
    url="$(git remote get-url origin 2>/dev/null)" || return 1
    case "$url" in
        https://github.com/*|git@github.com:*) ;;
        *) return 1 ;;
    esac
    repo="$(printf '%s\n' "$url" | sed -E 's#^.*github\.com[:/]##; s#\.git$##; s#/$##')"
    case "$repo" in
        */*/*|/*|'') return 1 ;;
        */*) printf '%s\n' "$repo" ;;
        *) return 1 ;;
    esac
}

github_token() {
    local token="${GH_TOKEN:-${GITHUB_TOKEN:-}}"
    if [ -z "$token" ]; then
        token="$(printf 'protocol=https\nhost=github.com\n\n' \
            | git credential fill 2>/dev/null \
            | sed -n 's/^password=//p')"
    fi
    printf '%s\n' "$token"
}

github_api() {
    local method="$1" path="$2" token="$3" body="${4:-}"
    local args=(-sS -X "$method"
        -H "Authorization: Bearer $token"
        -H 'Accept: application/vnd.github+json'
        -H 'X-GitHub-Api-Version: 2022-11-28')
    if [ -n "$body" ]; then
        args+=(-H 'Content-Type: application/json' --data "$body")
    fi
    curl "${args[@]}" "https://api.github.com${path}"
}

# Create the GitHub release for a tag and attach the helper scripts, so users
# can download and run them without cloning the repo. Idempotent: an existing
# release is reused and previously attached assets are replaced.
create_release() {
    local tag="$1" ref="$2" repo token notes existing id body created asset_name
    local asset_names=(vsccc.sh vsccc.ps1)
    repo="$(github_repo)" || {
        echo "publish.sh: cannot derive a GitHub repo from the origin remote" >&2
        return 1
    }
    token="$(github_token)"
    if [ -z "$token" ]; then
        echo "publish.sh: no GitHub token; set GH_TOKEN/GITHUB_TOKEN or log in so the git credential helper can supply one" >&2
        return 1
    fi
    command -v jq >/dev/null 2>&1 || {
        echo "publish.sh: creating the GitHub release needs jq on PATH" >&2
        return 1
    }

    notes="$(cat <<EOF
Sandbox kit: \`$ref\`

## Quick start

Download \`vsccc.sh\` (Linux/macOS) or \`vsccc.ps1\` (Windows) from this release
and install the \`vsccc\` command:

\`\`\`sh
chmod +x vsccc.sh
./vsccc.sh install
\`\`\`

\`\`\`powershell
./vsccc.ps1 install
\`\`\`

Then run it from the project you want to open in VS Code:

\`\`\`sh
vsccc up
\`\`\`

It creates the sandbox from \`$ref\`, mounts the current directory, and connects
VS Code Desktop via Remote - SSH. See the kit README for prerequisites
(\`sbx login\`, \`sbx setup ssh\`, the \`code\` CLI, and the kit source allowlist).
EOF
)"

    existing="$(github_api GET "/repos/$repo/releases/tags/$tag" "$token" 2>/dev/null || true)"
    if printf '%s' "$existing" | jq -e '.id' >/dev/null 2>&1; then
        id="$(printf '%s' "$existing" | jq -r '.id')"
        printf 'publish.sh: GitHub release %s already exists\n' "$tag"
    else
        body="$(jq -n \
            --arg tag "$tag" \
            --arg name "$tag" \
            --arg notes "$notes" \
            '{tag_name: $tag, name: $name, body: $notes, draft: false, prerelease: false}')"
        created="$(github_api POST "/repos/$repo/releases" "$token" "$body")" || {
            echo "publish.sh: could not create the GitHub release for $tag" >&2
            return 1
        }
        id="$(printf '%s' "$created" | jq -r '.id')"
        [ -n "$id" ] && [ "$id" != "null" ] || {
            echo "publish.sh: GitHub release response did not include an id" >&2
            return 1
        }
        printf 'publish.sh: created GitHub release %s\n' "$tag"
    fi

    for asset_name in "${asset_names[@]}"; do
        asset="$(github_api GET "/repos/$repo/releases/$id/assets" "$token" \
            | jq -r --arg n "$asset_name" '.[] | select(.name == $n) | .id' | head -1)"
        if [ -n "$asset" ]; then
            github_api DELETE "/repos/$repo/releases/assets/$asset" "$token" >/dev/null
        fi
        curl -fsS -X POST \
            -H "Authorization: Bearer $token" \
            -H 'Accept: application/vnd.github+json' \
            -H 'Content-Type: text/plain' \
            --data-binary "@$asset_name" \
            "https://uploads.github.com/repos/$repo/releases/$id/assets?name=$asset_name" >/dev/null || {
            echo "publish.sh: could not attach $asset_name to the GitHub release" >&2
            return 1
        }
        printf 'publish.sh: attached %s to https://github.com/%s/releases/tag/%s\n' \
            "$asset_name" "$repo" "$tag"
    done
}

image="${KIT_IMAGE:-ghcr.io/harindaka/sbx-vscode-commandcode}"
bump_arg="${1:-patch}"
dry_run="${DRY_RUN:-0}"

case "$bump_arg" in
    -h|--help|help)
        usage
        exit 0
        ;;
esac

cd "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

command -v sbx >/dev/null 2>&1 || {
    echo "publish.sh: sbx is not on PATH" >&2
    exit 2
}
git rev-parse --is-inside-work-tree >/dev/null 2>&1 || {
    echo "publish.sh: not a git repository" >&2
    exit 2
}

# Recreate just the GitHub release for an already published tag.
release_only="${RELEASE_ONLY:-}"
if [ -n "$release_only" ]; then
    [[ "$release_only" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
        echo "publish.sh: RELEASE_ONLY must be a tag like vX.Y.Z" >&2
        exit 2
    }
    git rev-parse -q --verify "refs/tags/$release_only" >/dev/null || {
        echo "publish.sh: tag $release_only does not exist" >&2
        exit 1
    }
    if [ "$dry_run" = "1" ]; then
        printf 'publish.sh: dry run (release only)\n  repo:     %s\n  tag:      %s\n  assets:   vsccc.sh vsccc.ps1\n' \
            "$(github_repo || echo '<unknown>')" "$release_only"
        exit 0
    fi
    create_release "$release_only" "$image:${release_only#v}"
    exit 0
fi

# Allow the release-managed files to be dirty; everything else must be committed.
dirty="$(git status --porcelain --untracked-files=all \
    | grep -vE '^(\?\?|A |M | M|MM) (VERSION|publish\.sh|publish\.ps1)$' || true)"
if [ -n "$dirty" ]; then
    printf 'publish.sh: working tree is not clean; commit or stash first:\n%s\n' "$dirty" >&2
    exit 1
fi

[ -f VERSION ] || {
    echo "publish.sh: VERSION file is missing" >&2
    exit 1
}
current="$(tr -d '[:space:]' < VERSION)"
if ! [[ "$current" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "publish.sh: invalid VERSION '$current'" >&2
    exit 1
fi

if [[ "$bump_arg" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    new="$bump_arg"
else
    case "$bump_arg" in
        patch|minor|major) ;;
        *)
            echo "publish.sh: unknown bump '$bump_arg'" >&2
            usage >&2
            exit 2
            ;;
    esac
    IFS=. read -r major minor patch_part <<< "$current"
    case "$bump_arg" in
        major)
            major=$((10#$major + 1))
            minor=0
            patch_part=0
            ;;
        minor)
            minor=$((10#$minor + 1))
            patch_part=0
            ;;
        patch) patch_part=$((10#$patch_part + 1)) ;;
    esac
    new="$major.$minor.$patch_part"
fi

tag="v$new"
ref="$image:$new"

if git rev-parse -q --verify "refs/tags/$tag" >/dev/null; then
    echo "publish.sh: tag $tag already exists" >&2
    exit 1
fi

old_ref="ghcr.io/harindaka/sbx-vscode-commandcode:$current"

extension_version="$(resolve_latest_extension)" || {
    echo "publish.sh: could not resolve the latest Command Code extension version" >&2
    exit 1
}

if [ "$dry_run" = "1" ]; then
    printf 'publish.sh: dry run\n  version:   %s -> %s\n  artifact:  %s\n  tag:       %s\n  extension: %s (latest)\n  release:   %s %s\n' \
        "$current" "$new" "$ref" "$tag" "$extension_version" \
        "$(github_repo || echo '<unknown>')" \
        "$([ "${SKIP_RELEASE:-0}" = "1" ] && echo skipped || echo "with vsccc.sh, vsccc.ps1")"
    exit 0
fi

ensure_registry_login "$(registry_host "$image")"

replace_ref() {
    local file="$1" tmp
    grep -qF "$old_ref" "$file" || {
        echo "publish.sh: $file does not reference $old_ref" >&2
        exit 1
    }
    tmp="$(mktemp)"
    sed "s|$old_ref|$ref|g" "$file" > "$tmp"
    cat "$tmp" > "$file"
    rm -f "$tmp"
}

if [ "$new" != "$current" ]; then
    printf '%s\n' "$new" > VERSION
    replace_ref vsccc.sh
    replace_ref vsccc.ps1
    replace_ref README.md
fi

sbx kit validate .

rm -rf dist
mkdir -p dist
cp spec.yaml README.md LICENSE dist/
cp -R files dist/

bake_extension_version() {
    local file="$1" version="$2" tmp
    tmp="$(mktemp)"
    awk -v ver="$version" '
        /^args:/ { in_args = 1 }
        in_args && /^    default:/ {
            sub(/default:.*/, "default: \"" ver "\"")
            in_args = 0
        }
        { print }
    ' "$file" > "$tmp"
    cat "$tmp" > "$file"
    rm -f "$tmp"
    grep -q "default: \"$version\"" "$file"
}

bake_extension_version dist/spec.yaml "$extension_version" || {
    echo "publish.sh: could not pin the extension version in dist/spec.yaml" >&2
    exit 1
}
printf 'publish.sh: extension pinned to %s\n' "$extension_version"

sbx kit validate dist

printf 'publish.sh: artifact contents:\n'
(cd dist && find . -type f | sort | sed 's|^\./|  |')

if [ "$new" != "$current" ] || ! git ls-files --error-unmatch VERSION >/dev/null 2>&1; then
    git add VERSION vsccc.sh vsccc.ps1 README.md
    git commit -m "release: $tag"
fi

echo "publish.sh: pushing $ref"
if [ "${KIT_SIGN:-0}" = "1" ]; then
    sbx kit push dist "$ref" --sign || push_failed=1
else
    sbx kit push dist "$ref" || push_failed=1
fi
if [ "${push_failed:-0}" = "1" ]; then
    printf 'publish.sh: push failed; the release commit for %s is local only.\n' "$tag" >&2
    printf 'publish.sh: retry with: ./publish.sh %s\n' "$new" >&2
    exit 1
fi

git tag -a "$tag" -m "Release $tag"
git push origin HEAD
git push origin "$tag"

echo "publish.sh: published $ref and pushed $tag"

if [ "${SKIP_RELEASE:-0}" = "1" ]; then
    echo "publish.sh: SKIP_RELEASE=1; not creating a GitHub release"
elif ! create_release "$tag" "$ref"; then
    echo "publish.sh: kit and tag are published, but the GitHub release failed." >&2
    echo "publish.sh: retry with: RELEASE_ONLY=$tag ./publish.sh" >&2
    exit 1
fi

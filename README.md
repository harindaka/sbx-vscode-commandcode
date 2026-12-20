# Command Code agent sandbox kit

An [sbx](https://docs.docker.com/ai/sandboxes/) sandbox kit for running VS Code
Desktop's **Remote - SSH** against a microVM. The editor UI stays on your host;
the workspace, terminals, and the Command Code extension run inside the
sandbox.

Use the `vsccc` helper to drive the kit. It creates, starts, and connects the
sandbox in one command.

## Prerequisites

- Docker Sandboxes (`sbx`) installed and signed in: `sbx login`
- VS Code Desktop with the **Remote - SSH** extension
  (`ms-vscode-remote.remote-ssh`)
- The `code` CLI on `PATH` (VS Code: **Shell Command: Install 'code' command in
  PATH**)

Everything else is handled for you: `vsccc up` adds the kit's registry as an
allowed kit source, runs `sbx setup ssh` so Remote - SSH can resolve the sandbox
name, and sets up the API key.

## Quickstart

### Install `vsccc`

Install the helper straight from the latest release.

Linux and macOS:

```sh
curl -fsSL https://github.com/harindaka/sbx-vscode-commandcode/releases/latest/download/vsccc.sh | bash -s -- install
```

Windows (PowerShell 5.1 or PowerShell 7+):

```powershell
& ([scriptblock]::Create($($t = (iwr 'https://github.com/harindaka/sbx-vscode-commandcode/releases/latest/download/vsccc.ps1' -UseBasicParsing).Content; if ($t -is [byte[]]) { [Text.Encoding]::UTF8.GetString($t) } else { $t }))) install
```

The PowerShell form needs the `[scriptblock]::Create` wrapper, which is what
lets it take the `install` argument; a bare `iwr ... | iex` cannot pass
arguments. GitHub serves release assets as `application/octet-stream`, so on
PowerShell 5.1 `(iwr ...).Content` comes back as a `byte[]` rather than text;
the inline `[Text.Encoding]::UTF8.GetString` branch decodes it before the
scriptblock is created. PowerShell 7 returns a string and takes the `else`
branch.

`install` puts `vsccc` on your `PATH`, so it can be run from any directory:

| Platform | Command | PATH entry |
| --- | --- | --- |
| Linux | `~/.local/bin/vsccc` | symlink; `~/.local/bin` is on `PATH` in most distributions |
| macOS | `~/.local/bin/vsccc` | symlink |
| Windows | `vsccc.cmd` | `%LOCALAPPDATA%\vsccc\bin` appended to the user `Path` |

`XDG_BIN_HOME` overrides the link location when set. If the chosen directory is
not on `PATH`, `install` says so instead of guessing where to write. It never
edits your shell profile, and it leaves any existing file or symlink named
`vsccc` alone.

It also registers file explorer menu entries (see
[File explorer menu entries](#file-explorer-menu-entries)).

### Spin up the sandbox

Run `up` from the project you want to open. The first run prompts for the
Command Code API key, stores it, creates the sandbox, and connects VS Code
Desktop to it:

```sh
vsccc up
```

That is the whole flow. `up` is idempotent: running it again reconnects to the
same sandbox.

The workspace is mounted at the same absolute path inside the sandbox. For
example, if you ran the command from `/home/you/src/my-project`, the sandbox
sees it at `/home/you/src/my-project`, and VS Code opens that path.

The kit also points `/home/agent/workspace` — the base image's default
workdir — at that path, so opening the default folder still lands in the
project. `vsccc up` opens the workspace's actual path instead.

The first connection downloads the VS Code Server into the sandbox. The kit's
network allow list covers the download and the Marketplace.

### Workspace Trust

VS Code asks *"Do you trust the authors of the files in this folder?"* the first
time it opens a folder. Workspace Trust is evaluated by the desktop client, not
the sandbox, so nothing in the kit can suppress it. `vsccc up` passes
`--disable-workspace-trust` to `code`, which turns the feature off for the
window it opens and skips the prompt.

## Using `vsccc`

```sh
vsccc up [--api-key] [--docker-base] [--local-kit PATH] [--name NAME]
         [DIR | FILE.code-workspace]          # create/start and connect
vsccc down [NAME]                             # pause, keep state
vsccc rm [NAME]                               # delete the sandbox
vsccc ls                                      # list sandboxes
vsccc install                                 # add "Open in VSCCC Sandbox" to the file explorer
vsccc uninstall                               # remove it again
```

### `up`

`up` starts the sandbox if it is stopped, creates it from the kit if it does
not exist, then connects VS Code and opens the sandbox's workspace in one step.
It is idempotent, so running it again just reconnects.

The target defaults to the current directory, and the sandbox name is derived
from its path (`vsccc-dir-sbx-<folder>-<hash>`). With an explicit name
(`--name my-sandbox`), it opens `ssh-remote+my-sandbox.sbx` with the host path
mounted into the sandbox:

```sh
code --disable-workspace-trust --remote "ssh-remote+my-sandbox.sbx" /home/you/src/my-project
```

The folder is the host path mounted into the sandbox, so VS Code opens the real
project location rather than the `/home/agent/workspace` alias.

Pass `--name` to create or reconnect to a differently named sandbox, and
optionally a directory or `.code-workspace` path as the positional argument (it
defaults to the current directory):

```sh
vsccc up --name my-sandbox /path/to/project
```

The target only applies when the sandbox is created: `up` runs from that
directory, so a new sandbox mounts it. Reconnecting to an existing sandbox keeps
the workspace it was created with, and it works from any directory.

There is no separate step for Remote - SSH configuration: `vsccc` runs
`sbx setup ssh` before it connects, writing the `Host *.sbx` entry Remote - SSH
resolves the sandbox through. Without that entry the sandbox name does not
resolve, VS Code cannot detect the remote platform, and it prompts *"select the
platform of the remote host"* instead of connecting.

### Docker base image

The kit defaults to the shell base image, which has no Docker daemon and no
engine. To create the sandbox with an isolated Docker Engine instead, pass
`--docker-base`:

```sh
vsccc up --docker-base
```

`--docker-base` only applies when the sandbox is created; on an existing
sandbox `up` fails rather than ignoring it.

The engine is not your host's: it cannot see host images, containers, or the
host daemon. The Docker Hub hosts it needs for pulls are already in
`permissions.network.allow`.

### Local kit checkout

By default `vsccc` uses the published kit matching its release. To run the kit
from a local checkout instead:

```sh
vsccc up --local-kit "$PWD" --name my-sandbox
```

`--local-kit` is creation-time only: if the named sandbox already exists, `up`
fails and asks you to remove it first.

### VS Code workspace files

The `up` target can be a `.code-workspace` file instead of a directory. `vsccc`
reads its `folders` list (JSON with comments and trailing commas is accepted),
resolves relative paths against the workspace file's directory, and mounts the
workspace file's parent directory plus every folder outside it. Mounting the
parent keeps the workspace file itself editable inside the sandbox, while
relative folder paths resolve to the same absolute paths inside the sandbox.
Nested paths are dropped so nothing is mounted twice.

Sandboxes opened from a workspace file are named
`vsccc-ws-sbx-<file>-<hash>`, with the hash derived from the workspace file's full
path, so different workspace files — even with the same basename — can be open
at the same time in separate sandboxes. Opening the same file again reuses its
sandbox. If the workspace file's folders changed, so the mounted paths differ
from the existing sandbox, `vsccc` recreates that sandbox automatically with
the new mounts (and prints that it is doing so). A name collision with a
sandbox created for another workspace file gets a numeric suffix (`-2`, `-3`,
…). Passing `--name NAME` uses an explicit name; if that sandbox exists with
different mounts, it is recreated too. This is necessary because `sbx` mounts
are fixed at creation time.

### API key

The extension authenticates with a Command Code API key. The key is *never*
placed inside the sandbox. The kit declares the key as an sbx credential for
`api.commandcode.ai`, so the host-side sbx proxy injects it into the extension's
outbound requests: the sandbox process sees only the fixed `proxy-managed`
sentinel in its environment, and no process inside the sandbox can read the key.

`vsccc up` sets everything up. The first time, with no key stored yet, it
prompts for the Command Code API key, stores it, authorizes it, and creates the
sandbox:

```sh
vsccc up
```

Later `up` runs reuse the stored key and do not prompt. An empty entry at the
prompt is rejected and leaves any stored key untouched. The key is read without
echoing and handed to `sbx` on standard input, so it never appears in shell
history or process arguments.

Authorization happens once per host: `vsccc up` writes the approval itself, and
the approval is read when the sandbox is created, so it must exist before then.
The key itself is read on every request, so it can change later.

### Rotating the key

To supply a different key — a replacement, or to rotate an expired one — pass
`--api-key`, which always prompts and overwrites the stored key:

```sh
vsccc up --api-key
```

On an existing sandbox it rotates the key without recreating. The proxy looks up
the stored key for each outbound request, so a new key takes effect immediately
— no restart or recreate. The next request the extension makes uses the new
key.

### Unattended use

For unattended use (CI, no terminal), `up` cannot prompt. Run `vsccc up
--api-key` once interactively on the host to store and authorize the key; later
terminal-less `up` runs reuse it. A terminal-less `up` with no stored key stops
with a message rather than creating a sandbox that cannot authenticate.

### Full Access mode

The kit seeds the extension's **Full Access** mode (bypass permissions) so the
agent runs shell commands and edits files without approval prompts. It does this
with a static file baked into the kit, `files/home/.commandcode/settings.json`,
which the sandbox engine copies to `/home/agent/.commandcode/settings.json` at
creation. Because it is part of the kit, it applies however the sandbox is
created.

The file sets `permissions.defaultMode` to `"bypass"`, the value the extension
calls **Full Access** (the same as picking it in the extension). It only affects
sandboxes created from this kit.

Settings live in the sandbox's home directory, not the mounted workspace, so the
seed never touches your project's `.commandcode/settings.json`. If you change the
mode in the extension, the change persists across stops and restarts; to reseed
it, recreate the sandbox (`vsccc rm NAME` then `vsccc up`).

### Command Code extension

The kit preinstalls `commandcode.commandcode-vscode` into
`~/.vscode-server/extensions`, so the extension is available in the remote
window without a separate install. The checked-in spec resolves `latest` when
each sandbox is created; the publish script replaces that with the newest
Marketplace version at publish time, so a published artifact is reproducible.

The release you install from the Releases page already matches a kit version
pinned to the newest Command Code extension available when it was published, so
there is nothing to configure.

If the extension does not appear after the first connection, run **Developer:
Reload Window** or install it once from the Extensions view.

## Lifecycle

```sh
vsccc down my-sandbox        # pause, keep installed tools and state
vsccc up --name my-sandbox   # start it again and reconnect VS Code
vsccc rm my-sandbox          # delete the sandbox and everything in it
vsccc ls                     # list sandboxes
```

`down` only pauses the sandbox: its workspace mounts stay part of the sandbox
and are restored when `up` reattaches to it. A sandbox's mounts are fixed when
it is created; changing them requires removing and recreating the sandbox.

For a sandbox created without `--name`, pass the derived name shown by
`vsccc ls` to `down` and `rm`.

## File explorer menu entries

`install` adds an **Open in VSCCC Sandbox** entry for folders and an **Open with
VSCCC** entry that appears only when a `.code-workspace` file is right-clicked,
so you can open either in a sandbox without a terminal:

```sh
vsccc install
```

Installing straight from the Releases page works in one command too — when the
script is piped rather than run from a file, `install` downloads a copy into the
data directory itself. See [Quickstart](#quickstart) for the one-liners; both
forms accept `--from URL` to install a different copy.

It copies the helper to a per-user data directory, writes a launcher next to it,
and registers the menu entry for the file managers it finds:

| Platform | Folder entry | `.code-workspace` entry |
| --- | --- | --- |
| Linux | Nautilus/Nemo/Caja script, plus a Dolphin service menu | Dolphin service menu with a local `*.code-workspace` MIME type; Nautilus/Nemo/Caja Python menu-provider extension |
| macOS | Finder Quick Action (also in the Services menu) | `~/Applications/VSCCC.app` registered for the `code-workspace` file type, shown under **Open With** |
| Windows | Explorer context menu on folders and folder backgrounds | Explorer context menu on `.code-workspace` files |

The folder entry runs the equivalent of `vsccc up <folder>`, which starts or
reconnects to a sandbox named `vsccc-dir-sbx-<folder>-<hash>`. The
`.code-workspace` entry runs `vsccc up <file>`. In both cases the hash is derived
from the full path, so two projects or workspace files that share a basename get
separate sandboxes, and clicking the same target again reopens the sandbox it
created. Because the first `up` prompts for the Command Code API key, the entry
launches the helper in a terminal (or a PowerShell window on Windows) so the
prompt can be answered.

The Nautilus, Nemo, and Caja extensions require their Python file-manager
bindings (`python3-nautilus`, `nemo-python`, `python3-caja`); `install` warns
when a binding is not detected. The Dolphin MIME definition is written to
`~/.local/share/mime/packages/vsccc-workspace.xml`.

Remove the entries again with:

```sh
vsccc uninstall
```

That removes the menu entries, the installed copy, the `vsccc` command, the
Nautilus/Nemo/Caja extensions, the Dolphin MIME definition, the macOS `VSCCC`
app and, on Windows, the `Path` entry and registry keys. Restart the file
manager afterwards so it reloads its context-menu plugins.

To update an existing install, run the [Quickstart](#quickstart) install command
again — it overwrites the installed copy, refreshes the launcher, and rewrites
the menu entries in place. Updating replaces only the helper scripts; the
sandboxes you created keep their state and their names.

You can also run `install` from the installed copy itself
(`~/.local/share/vsccc/vsccc.sh`, or `%LOCALAPPDATA%\vsccc\vsccc.ps1` on Windows),
but it only re-registers the menu pointing at the version already installed;
grabbing the new script first is what actually upgrades it.

## The `vsccc` helper

`vsccc` is a convenience command with identical behavior on Linux, macOS, and
Windows (Windows PowerShell 5.1 or PowerShell 7+). It bundles the common flow
into one command: `up` creates the sandbox, attaches to it, or starts it when
it is stopped, and then connects VS Code Desktop to the mounted workspace. It is
idempotent, so re-running just reconnects.

The command comes from a small bootstrap script published on the
[Releases page](https://github.com/harindaka/sbx-vscode-commandcode/releases):
each release attaches a helper that matches that kit version, `vsccc.sh` for
Linux/macOS and `vsccc.ps1` for Windows. Running its `install` command puts
`vsccc` on your `PATH` — see [Quickstart](#quickstart) for the one-liners.

Once installed, run it from the project directory you want to open:

```sh
vsccc up
```

It needs `sbx` and the `code` CLI on `PATH` (see Prerequisites). On Windows that
means the `code` CLI must resolve in PowerShell (the default install adds
`bin\code.cmd` to `PATH`), and PowerShell 5.1 or later (`powershell` or `pwsh`;
`install` uses whichever it finds, preferring `pwsh`).

## Notes

- The VS Code Server is not baked into the kit. Remote - SSH downloads the
  version matching your desktop client on the first connection, so it is always
  current; the kit's allow list covers the download hosts.
- The base image defaults to `docker.io/sbx/shell-image:latest` (maintained,
  Ubuntu, rebuilt nightly). It ships the Docker CLI but no engine, so `docker`
  has no daemon to talk to. Use `vsccc up --docker-base` for an isolated Docker
  Engine.
- This kit installs the VS Code extension only. If you also want the `cmd` CLI
  in the integrated terminal, add this to `setup.install` in [spec.yaml](spec.yaml):

  ```yaml
  - command: npm install -g command-code
    user: "0"
    description: Install the Command Code CLI
  ```

## Publishing the kit

```sh
./publish.sh patch     # or minor, major, or an explicit X.Y.Z
```

`publish.sh` validates the kit, resolves the newest Command Code extension from
the Marketplace, stages `spec.yaml`, `README.md`, `LICENSE`, and the `files/`
directory into `dist/` (`sbx kit push` archives every file in the directory,
including `.git/`, so it must never run from the repo root), pins the extension
version in the staged spec, bumps `VERSION`, updates the reference in `vsccc.sh`,
`vsccc.ps1`, and this README, commits, pushes the kit, then tags and pushes
`vX.Y.Z`, and finally creates a GitHub release for that tag with both helpers
attached.

Windows PowerShell 5.1 or 7+ users can run `./publish.ps1` instead; it is a port
of `publish.sh` with the same arguments, environment variables, and steps. It
does not need `jq` or `curl`, since it uses PowerShell's built-in JSON and HTTP
support.

It needs a clean working tree (apart from `VERSION` and the publish scripts,
which it manages) and registry credentials. If it cannot find GHCR credentials
in the Docker config, it runs `docker login ghcr.io` when the Docker CLI is
available; you can also log in ahead of time with `docker login ghcr.io`,
`sbx login`, or `sbx secret set --registry ghcr.io`. Set `KIT_IMAGE` to push
somewhere else and `KIT_SIGN=1` for keyless Sigstore signing. Make the GHCR
package public in its settings if others should pull it without credentials.
Every push also attaches SLSA provenance.

The GitHub release needs a token with `Contents: write` for this repo. Set
`GH_TOKEN` or `GITHUB_TOKEN`; otherwise the script reads one from the git
credential helper for `github.com`. `publish.sh` requires `jq` on `PATH` to
create the release; `publish.ps1` does not. Skip it with `SKIP_RELEASE=1`, or
recreate it for an already published tag without re-pushing the kit using
`RELEASE_ONLY=v0.1.4 ./publish.sh` (`$env:RELEASE_ONLY = 'v0.1.4'; ./publish.ps1`
on Windows).

Manual equivalent:

```sh
sbx kit validate .
rm -rf dist && mkdir -p dist
cp spec.yaml README.md LICENSE dist/
cp -R files dist/
sbx kit push dist ghcr.io/harindaka/sbx-vscode-commandcode:0.2.9
```

This pushes the checked-in spec as-is, so the extension resolves `latest` at
sandbox creation instead of being pinned.

`vsccc` uses that reference by default. Pass `--local-kit` to try a local
checkout instead:

```sh
vsccc up --local-kit "$PWD" --name my-sandbox
```

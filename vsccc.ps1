#!/usr/bin/env pwsh
# Start, stop, or remove a sandbox from this kit for the current directory.
#
# Usage:
#   vsccc up [--api-key] [--docker-base] [--local-kit PATH] [NAME] [WORKSPACE]
#   vsccc open [--name NAME] [DIR | FILE.code-workspace]
#                                       # open DIR or a VS Code workspace file in a sandbox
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
# WORKSPACE may also be a .code-workspace file. Its folders are resolved
# relative to the file, and the file's parent directory is mounted read-write
# alongside every resolved folder outside it, so the workspace file is editable
# and relative folder paths work. Sandboxes created for a workspace file are
# named after its path and reused when opened again; if the mount set changed,
# the sandbox is recreated with the new mounts.
#
# Defaults: NAME=vsccc-sbx, WORKSPACE=$PWD,
#           KIT=ghcr.io/harindaka/sbx-vscode-commandcode:0.2.8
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
$ErrorActionPreference = 'Stop'

$kitRef = 'ghcr.io/harindaka/sbx-vscode-commandcode:0.2.8'
$defaultName = 'vsccc-sbx'
$fallbackFolder = '/home/agent/workspace'
$shellDockerImage = 'docker.io/sbx/shell-docker-image:latest'

function Write-Err {
    param([string]$Message)
    [Console]::Error.WriteLine($Message)
}

# Run a native command and capture its combined output and exit code. With
# $ErrorActionPreference = 'Stop', any write to the child's stderr is promoted
# to a terminating NativeCommandError, so '2>&1' and even '2>$null' throw when
# sbx prints a warning. Relaxing the preference to Continue for the duration of
# the call turns that into ordinary output, which the caller decides to surface
# or ignore; the exit code is captured alongside since $LASTEXITCODE is read
# after the finally block.
function Invoke-Sbx {
    param([scriptblock]$Call)
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $captured = & $Call 2>&1
        $code = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $previous
    }
    return [pscustomobject]@{ Output = @($captured); ExitCode = $code }
}

$dockerBase = $false
$localKit = $false
$apiKey = $false
$fromUrl = ''
$nameFlag = ''
$nameFlagSet = $false
$positional = [System.Collections.Generic.List[string]]::new()
for ($i = 0; $i -lt $args.Count; $i++) {
    $arg = $args[$i]
    if ($arg -eq '--api-key') {
        $apiKey = $true
    } elseif ($arg -eq '--docker-base') {
        $dockerBase = $true
    } elseif ($arg -eq '--name') {
        if ($i + 1 -ge $args.Count) {
            Write-Err 'vsccc: --name needs a sandbox name'
            exit 2
        }
        $nameFlag = $args[$i + 1]
        $nameFlagSet = $true
        $i++
    } elseif ($arg -like '--name=*') {
        $nameFlag = $arg.Substring('--name='.Length)
        $nameFlagSet = $true
    } elseif ($arg -eq '--from') {
        if ($i + 1 -ge $args.Count) {
            Write-Err 'vsccc: --from needs a URL'
            exit 2
        }
        $fromUrl = $args[$i + 1]
        $i++
    } elseif ($arg -like '--from=*') {
        $fromUrl = $arg.Substring('--from='.Length)
    } elseif ($arg -eq '--local-kit') {
        if ($i + 1 -ge $args.Count) {
            Write-Err 'vsccc: --local-kit needs a path to a local kit'
            exit 2
        }
        $kitRef = $args[$i + 1]
        $localKit = $true
        $i++
    } elseif ($arg -like '--local-kit=*') {
        $kitRef = $arg.Substring('--local-kit='.Length)
        $localKit = $true
    } else {
        $positional.Add($arg)
    }
}

$cmd = if ($positional.Count -ge 1) { $positional[0] } else { '' }
$name = if ($positional.Count -ge 2) { $positional[1] } else { $defaultName }
$workspace = if ($positional.Count -ge 3) { $positional[2] } else { (Get-Location).Path }

if ($nameFlagSet) {
    if ($cmd -ne 'open') {
        Write-Err "vsccc: --name is only valid with 'open'"
        exit 2
    }
    if (-not $nameFlag) {
        Write-Err 'vsccc: --name needs a non-empty sandbox name'
        exit 2
    }
}

$workspaceMode = $false
$workspaceFile = ''
$workspaceRoots = @()
$nameExplicit = $false

# Read the workspace path the kit linked /home/agent/workspace to. It equals
# the host path on Windows bind mounts, so VS Code opens the real folder.
function Get-SandboxFolder {
    param([string]$Name)
    $r = Invoke-Sbx { & sbx exec -- $Name readlink -f /home/agent/workspace }
    if ($r.ExitCode -ne 0) { return $null }
    $line = $r.Output | Select-Object -First 1
    if ($null -eq $line -or "$line".Trim() -eq '') { return $null }
    return "$line".Trim()
}

function Test-SandboxExists {
    param([string]$Name)
    $r = Invoke-Sbx { & sbx ls -q }
    if ($r.ExitCode -ne 0) { return $false }
    foreach ($line in $r.Output) {
        if ("$line".Trim() -eq $Name) { return $true }
    }
    return $false
}

function Test-SecretStored {
    $r = Invoke-Sbx { & sbx secret ls --service commandcode --json }
    if ($r.ExitCode -ne 0) { return $false }
    return (($r.Output -join "`n") -match '"name"\s*:\s*"commandcode"')
}

# Read the API key from the terminal ourselves rather than letting 'sbx secret
# set' prompt, because an empty entry at its prompt still overwrites the stored
# key with an empty value. Returns the trimmed key, or '' when none was entered.
function Read-ApiKey {
    $secure = Read-Host -AsSecureString 'Command Code API key'
    if (-not $secure) { return '' }
    $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure)
    try {
        $plain = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr)
    } finally {
        [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr)
    }
    return ($plain -replace '\s', '')
}

# Store the supplied key, always overwriting: '--api-key' means "use this key".
# Returns $false (leaving the stored key untouched) when no key was entered.
function Set-ApiKey {
    $key = Read-ApiKey
    if (-not $key) {
        Write-Err 'vsccc: no key entered; the stored key is unchanged'
        return $false
    }
    # 'sbx secret set' prints its own prompt and status to stderr even when the
    # value arrives on stdin, so capture both streams and only surface them on
    # failure (where the diagnostic is the point).
    $r = Invoke-Sbx { $key | & sbx secret set commandcode --force }
    if ($r.ExitCode -ne 0) {
        if ($r.Output) { Write-Err (($r.Output | Out-String).TrimEnd()) }
        return $false
    }
    Write-Err 'vsccc: stored the Command Code API key'
    return $true
}

# sbx stores credential approvals in credentials.yaml. There is no
# non-interactive sbx command to add one, so append the commandcode binding
# ourselves, keeping any bindings already in the file. Path mirrors sbx's own
# resolution: an absolute $env:XDG_CONFIG_HOME, then the home directory, then
# %APPDATA% on Windows.
function Get-CredentialsFile {
    if ($env:XDG_CONFIG_HOME -and ([System.IO.Path]::IsPathRooted($env:XDG_CONFIG_HOME))) {
        return (Join-Path $env:XDG_CONFIG_HOME 'sbx/credentials.yaml')
    } elseif ($env:HOME) {
        return (Join-Path $env:HOME '.config/sbx/credentials.yaml')
    } elseif ($env:APPDATA) {
        return (Join-Path $env:APPDATA 'sbx/credentials.yaml')
    }
    return $null
}

function Test-BindingPresent {
    $file = Get-CredentialsFile
    if (-not $file -or -not (Test-Path -LiteralPath $file)) { return $false }
    $text = Get-Content -LiteralPath $file -Raw
    if (-not $text) { return $false }
    return (($text -match '(?m)^\s+commandcode:\s*$') -and ($text -match 'api\.commandcode\.ai'))
}

function Add-Binding {
    $file = Get-CredentialsFile
    if (-not $file) {
        Write-Err 'vsccc: cannot locate a config directory for sbx credentials.yaml'
        return $false
    }
    $dir = Split-Path -Parent $file
    if ($dir -and -not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
    }
    $block = "bindings:`n    commandcode:`n        apiKey:`n            domains:`n                - api.commandcode.ai`n"

    if (-not (Test-Path -LiteralPath $file) -or (Get-Item -LiteralPath $file).Length -eq 0) {
        [System.IO.File]::WriteAllText($file, $block)
        return $true
    }

    $text = Get-Content -LiteralPath $file -Raw
    if ($text -match '(?m)^\s+commandcode:\s*$') { return $true }

    if ($text -match '(?m)^bindings:\s*\{\}\s*$') {
        $text = [regex]::Replace($text, '(?m)^bindings:\s*\{\}\s*$', $block.TrimEnd("`n"))
        [System.IO.File]::WriteAllText($file, $text)
        return $true
    }

    if ($text -match '(?m)^bindings:\s*$') {
        $indent = 4
        $m = [regex]::Match($text, '(?m)^bindings:\s*$[^\n]*\n(\s+)\S')
        if ($m.Success) { $indent = $m.Groups[1].Length }
        $lines = $text -split "`n"
        $out = [System.Collections.Generic.List[string]]::new()
        $inserted = $false
        foreach ($line in $lines) {
            $out.Add($line)
            if (-not $inserted -and $line -match '^bindings:\s*$') {
                $p1 = ' ' * $indent
                $p2 = ' ' * ($indent * 2)
                $p3 = ' ' * ($indent * 3)
                $p4 = ' ' * ($indent * 4)
                $out.Add("${p1}commandcode:")
                $out.Add("${p2}apiKey:")
                $out.Add("${p3}domains:")
                $out.Add("${p4}- api.commandcode.ai")
                $inserted = $true
            }
        }
        [System.IO.File]::WriteAllText($file, ($out -join "`n"))
        return $true
    }

    $sep = if ($text.EndsWith("`n")) { '' } else { "`n" }
    [System.IO.File]::WriteAllText($file, $text + $sep + "`n" + $block)
    return $true
}

# Registry publisher prefix a kit reference is fetched from, e.g.
# 'ghcr.io/harindaka/' for 'ghcr.io/harindaka/kit:1.2.3'. Returns '' for a local
# path or a reference sbx does not resolve through kit.allowedSources.
function Get-KitSourcePrefix {
    param([string]$Ref)
    $ref = $Ref -replace '@.*$', ''
    if ($ref -match '^(/|\./|\.\./|~|file://|oci://|[A-Za-z]:)') { return '' }
    if ($ref.Contains('\') -or -not $ref.Contains('/')) { return '' }
    $registry = $ref.Split('/')[0]
    if (-not ($registry.Contains('.') -or $registry.Contains(':') -or $registry -eq 'localhost')) { return '' }
    $path = $ref.Substring($registry.Length + 1)
    $slash = $path.IndexOf('/')
    if ($slash -ge 0) { return "$registry/$($path.Substring(0, $slash))/" }
    return "$registry/"
}

# Add the kit's registry publisher prefix to kit.allowedSources when it is
# missing, so 'sbx run' does not refuse to resolve the kit. Idempotent; keeps
# any existing policy, including a '*' wildcard, and existing entries.
function Confirm-AllowedSource {
    param([string]$Ref)
    $prefix = Get-KitSourcePrefix $Ref
    if (-not $prefix) { return }
    # The plain format prints the JSON array on one line, so no JSON parser is
    # needed to read entries back out.
    $get = Invoke-Sbx { & sbx settings get kit.allowedSources }
    if ($get.ExitCode -ne 0) { return }
    $text = ($get.Output -join '')
    if ($text -notmatch '^\s*\[') { return }
    $inner = $text -replace '^\s*\[', '' -replace '\]\s*$', ''
    $allowed = @($inner -split ',' | ForEach-Object { ($_ -replace '"', '').Trim() } |
        Where-Object { $_ -ne '' })
    foreach ($entry in $allowed) {
        if ($entry -eq '*') { return }
        if ($Ref.StartsWith($entry, [System.StringComparison]::Ordinal)) { return }
    }
    $json = '["' + ((@($allowed) + @($prefix)) -join '","') + '"]'
    # Build the native command line ourselves: PowerShell's argument passing
    # strips the double quotes JSON needs on 5.1, and re-escapes them on 7.3+.
    $exitCode = $null
    $setOut = ''
    try {
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = (Get-Command sbx -ErrorAction SilentlyContinue).Source
        if (-not $psi.FileName) { $psi.FileName = 'sbx' }
        $psi.Arguments = 'settings set kit.allowedSources "' + ($json -replace '(\\*)"', '$1$1\"') + '"'
        $psi.UseShellExecute = $false
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $proc = [System.Diagnostics.Process]::Start($psi)
        $setOut = @($proc.StandardOutput.ReadToEnd(), $proc.StandardError.ReadToEnd()) -join ''
        $proc.WaitForExit()
        $exitCode = $proc.ExitCode
    } catch {
        $setOut = $_.Exception.Message
    }
    if ($exitCode -eq 0) {
        Write-Err "vsccc: added $prefix to kit.allowedSources"
    } else {
        Write-Err "vsccc: could not add $prefix to kit.allowedSources"
        Write-Err "vsccc: an administrator policy may forbid it; 'sbx run' reports if the kit cannot be resolved"
        if ($setOut) { Write-Err $setOut.TrimEnd() }
    }
}

# 'sbx setup ssh' writes the Host *.sbx entry Remote - SSH resolves the sandbox
# through. It is idempotent, so run it on every launch: without the entry the
# sandbox name does not resolve, VS Code cannot detect the remote platform, and
# it prompts "select the platform of the remote host" instead of connecting.
function Confirm-SshConfig {
    $r = Invoke-Sbx { & sbx setup ssh }
    if ($r.ExitCode -ne 0) {
        if ($r.Output) { Write-Err (($r.Output | Out-String).TrimEnd()) }
        Write-Err "vsccc: 'sbx setup ssh' failed; VS Code could not resolve the sandbox host"
        Write-Err "vsccc: run it yourself to see the error: sbx setup ssh"
        return $false
    }
    return $true
}

function Open-VSCode {
    param([string]$SbxName, [string]$Folder)
    if (-not (Get-Command code -ErrorAction SilentlyContinue)) {
        Write-Err "vsccc: the 'code' CLI is not on PATH"
        Write-Err "vsccc: in VS Code, run 'Shell Command: Install code command in PATH'"
        exit 2
    }
    if (-not (Confirm-SshConfig)) { exit 1 }
    # sbx setup ssh only configures Host *.sbx, so the sandbox name needs the suffix.
    # Workspace Trust is a client-side check, so it cannot be seeded from the kit.
    # This launch flag turns it off for the window we open, which skips the
    # "Do you trust the authors of this folder?" prompt.
    & code --disable-workspace-trust --remote "ssh-remote+$SbxName.sbx" $Folder
    $codeExit = $LASTEXITCODE
    exit $codeExit
}

# Sandbox name for a directory: 'vsccc-dir-sbx-<slug>-<hash>'. The hash keeps projects
# that share a basename in different parents apart, so the menu entry always
# reopens the folder that was clicked and never someone else's sandbox.
function Get-SandboxName {
    param([string]$Dir)
    $resolved = (Resolve-Path -LiteralPath $Dir).Path
    $leaf = Split-Path -Leaf $resolved
    $slug = ($leaf.ToLower() -replace '[^a-z0-9]+', '-').Trim('-')
    $slug = $slug.Substring(0, [Math]::Min(24, $slug.Length))
    if (-not $slug) { $slug = 'workspace' }
    $sha = [System.Security.Cryptography.SHA1]::Create()
    $bytes = $sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($resolved.ToLower()))
    $hash = [BitConverter]::ToString($bytes).Replace('-', '').Substring(0, 6).ToLower()
    return "vsccc-dir-sbx-$slug-$hash"
}

function Test-IsWorkspaceFile {
    param([string]$Path)
    if (-not $Path) { return $false }
    return ((Test-Path -LiteralPath $Path -PathType Leaf) -and ($Path -match '(?i)\.code-workspace$'))
}

function Get-NormalizedPath {
    param([string]$Path)
    $full = [System.IO.Path]::GetFullPath($Path)
    $root = [System.IO.Path]::GetPathRoot($full)
    if ($full.Length -gt $root.Length) {
        $trimChars = [char[]]@([char]'\', [char]'/')
        $full = $full.TrimEnd($trimChars)
    }
    return $full
}

function Test-SamePath {
    param([string]$A, [string]$B)
    return (Get-NormalizedPath $A).Equals((Get-NormalizedPath $B), [System.StringComparison]::OrdinalIgnoreCase)
}

function Test-IsAncestor {
    param([string]$Ancestor, [string]$Path)
    $a = Get-NormalizedPath $Ancestor
    $b = Get-NormalizedPath $Path
    if ($a.Equals($b, [System.StringComparison]::OrdinalIgnoreCase)) { return $true }
    $prefix = if ($a.EndsWith('\') -or $a.EndsWith('/')) { $a } else { $a + [System.IO.Path]::DirectorySeparatorChar }
    return $b.StartsWith($prefix, [System.StringComparison]::OrdinalIgnoreCase)
}

function Test-IsFilesystemRoot {
    param([string]$Path)
    $full = Get-NormalizedPath $Path
    $root = [System.IO.Path]::GetPathRoot($full)
    return $full.Equals($root, [System.StringComparison]::OrdinalIgnoreCase)
}

function ConvertFrom-JsonC {
    param([string]$Text)
    $sb = [System.Text.StringBuilder]::new()
    $inString = $false
    $escape = $false
    $inLine = $false
    $inBlock = $false
    $len = $Text.Length
    for ($i = 0; $i -lt $len; $i++) {
        $c = $Text[$i]
        $next = if ($i + 1 -lt $len) { $Text[$i + 1] } else { [char]0 }
        if ($inLine) {
            if ($c -eq "`n") { $inLine = $false; [void]$sb.Append($c) }
            continue
        }
        if ($inBlock) {
            if ($c -eq '*' -and $next -eq '/') { $inBlock = $false; $i++ }
            continue
        }
        if ($inString) {
            [void]$sb.Append($c)
            if ($escape) { $escape = $false }
            elseif ($c -eq '\') { $escape = $true }
            elseif ($c -eq '"') { $inString = $false }
            continue
        }
        if ($c -eq '"') { $inString = $true; [void]$sb.Append($c); continue }
        if ($c -eq '/' -and $next -eq '/') { $inLine = $true; $i++; continue }
        if ($c -eq '/' -and $next -eq '*') { $inBlock = $true; $i++; continue }
        [void]$sb.Append($c)
    }
    $noComments = $sb.ToString()
    $sb2 = [System.Text.StringBuilder]::new()
    $inString = $false
    $escape = $false
    $len = $noComments.Length
    for ($i = 0; $i -lt $len; $i++) {
        $c = $noComments[$i]
        if ($inString) {
            [void]$sb2.Append($c)
            if ($escape) { $escape = $false }
            elseif ($c -eq '\') { $escape = $true }
            elseif ($c -eq '"') { $inString = $false }
            continue
        }
        if ($c -eq '"') { $inString = $true; [void]$sb2.Append($c); continue }
        if ($c -eq ',') {
            $j = $i + 1
            while ($j -lt $len -and [char]::IsWhiteSpace($noComments[$j])) { $j++ }
            if ($j -lt $len -and ($noComments[$j] -eq '}' -or $noComments[$j] -eq ']')) { continue }
        }
        [void]$sb2.Append($c)
    }
    return $sb2.ToString()
}

# Parse a .code-workspace file and return the resolved mount plan. Folders are
# relative to the workspace file; its parent directory is mounted too so the
# file stays editable. Nested roots are dropped.
function Get-WorkspaceMountPlan {
    param([string]$File)
    $resolved = Resolve-Path -LiteralPath $File -ErrorAction SilentlyContinue
    if (-not $resolved -or -not (Test-Path -LiteralPath $resolved.Path -PathType Leaf)) {
        Write-Err "vsccc: cannot resolve workspace file: $File"
        exit 2
    }
    $workspaceFile = Get-NormalizedPath $resolved.Path
    $raw = [System.IO.File]::ReadAllText($workspaceFile)
    $clean = ConvertFrom-JsonC $raw
    try {
        $doc = $clean | ConvertFrom-Json
    } catch {
        Write-Err "vsccc: cannot parse workspace file: $workspaceFile"
        exit 2
    }
    if ($null -eq $doc -or -not ($doc.PSObject.Properties.Name -contains 'folders')) {
        Write-Err "vsccc: no folders found in workspace file: $workspaceFile"
        exit 2
    }
    $entries = @($doc.folders)
    if ($entries.Count -eq 0) {
        Write-Err "vsccc: no folders found in workspace file: $workspaceFile"
        exit 2
    }
    $parent = Split-Path -Parent $workspaceFile
    $folders = [System.Collections.Generic.List[string]]::new()
    foreach ($entry in $entries) {
        if ($null -eq $entry -or -not ($entry.PSObject.Properties.Name -contains 'path')) {
            Write-Err "vsccc: workspace folder entry has no path in: $workspaceFile"
            exit 2
        }
        $p = [string]$entry.path
        if (-not $p) {
            Write-Err "vsccc: workspace folder entry has an empty path in: $workspaceFile"
            exit 2
        }
        if (-not [System.IO.Path]::IsPathRooted($p)) {
            $p = Join-Path $parent $p
        }
        if (-not (Test-Path -LiteralPath $p -PathType Container)) {
            Write-Err "vsccc: workspace folder not found: $($entry.path) (resolved: $p)"
            exit 2
        }
        $rp = (Resolve-Path -LiteralPath $p).Path
        $folders.Add((Get-NormalizedPath $rp))
    }
    $parentResolved = (Resolve-Path -LiteralPath $parent).Path
    $parentNorm = Get-NormalizedPath $parentResolved
    $candidates = [System.Collections.Generic.List[string]]::new()
    foreach ($f in $folders) { $candidates.Add($f) }
    $candidates.Add($parentNorm)
    $minimal = [System.Collections.Generic.List[string]]::new()
    foreach ($c in $candidates) {
        $dup = $false
        foreach ($m in $minimal) {
            if (Test-SamePath $m $c) { $dup = $true; break }
        }
        if ($dup) { continue }
        $keep = $true
        foreach ($o in $candidates) {
            if (-not (Test-SamePath $o $c) -and (Test-IsAncestor $o $c)) {
                $keep = $false
                break
            }
        }
        if ($keep) { $minimal.Add($c) }
    }
    if ($minimal.Count -eq 0) {
        Write-Err "vsccc: could not determine mounts for workspace file: $workspaceFile"
        exit 2
    }
    $firstFolder = $folders[0]
    $primary = ''
    foreach ($m in $minimal) {
        if (Test-IsAncestor $m $firstFolder) { $primary = $m; break }
    }
    if (-not $primary) { $primary = $minimal[0] }
    $roots = [System.Collections.Generic.List[string]]::new()
    $roots.Add($primary)
    foreach ($c in $candidates) {
        if (Test-SamePath $c $primary) { continue }
        $inMinimal = $false
        foreach ($m in $minimal) {
            if (Test-SamePath $m $c) { $inMinimal = $true; break }
        }
        if (-not $inMinimal) { continue }
        $dup = $false
        foreach ($r in $roots) {
            if (Test-SamePath $r $c) { $dup = $true; break }
        }
        if (-not $dup) { $roots.Add($c) }
    }
    foreach ($r in $roots) {
        if (Test-IsFilesystemRoot $r) {
            Write-Err "vsccc: refusing to mount the filesystem root for $workspaceFile"
            exit 2
        }
    }
    return [pscustomobject]@{
        WorkspaceFile = $workspaceFile
        Roots = $roots.ToArray()
        Primary = $primary
    }
}

function Get-WorkspaceSandboxName {
    param([string]$File)
    $resolved = (Resolve-Path -LiteralPath $File).Path
    $leaf = Split-Path -Leaf $resolved
    $leaf = $leaf -replace '(?i)\.code-workspace$', ''
    $slug = ($leaf.ToLower() -replace '[^a-z0-9]+', '-').Trim('-')
    $slug = $slug.Substring(0, [Math]::Min(24, $slug.Length))
    if (-not $slug) { $slug = 'workspace' }
    $sha = [System.Security.Cryptography.SHA1]::Create()
    $bytes = $sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($resolved.ToLower()))
    $hash = [BitConverter]::ToString($bytes).Replace('-', '').Substring(0, 6).ToLower()
    return "vsccc-ws-sbx-$slug-$hash"
}

function Get-StateFile {
    param([string]$Name)
    return (Join-Path (Join-Path (Get-DataDir) 'sandboxes') $Name)
}

function Get-StateContent {
    param([string]$Kind, [string]$Workspace, [string[]]$Mounts)
    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add("kind=$Kind")
    $lines.Add("workspace=$Workspace")
    foreach ($m in $Mounts) { $lines.Add("mount=$m") }
    return ($lines -join "`n")
}

function Write-StateFile {
    param([string]$Name, [string]$Content)
    $file = Get-StateFile $Name
    $dir = Split-Path -Parent $file
    if (-not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
    }
    [System.IO.File]::WriteAllText($file, $Content + "`n", (New-Object System.Text.UTF8Encoding($false)))
}

function Test-StateMatches {
    param([string]$Name, [string]$Content)
    $file = Get-StateFile $Name
    if (-not (Test-Path -LiteralPath $file -PathType Leaf)) { return $false }
    $existing = [System.IO.File]::ReadAllText($file).TrimEnd([char[]]"`r`n")
    return ($existing -ceq $Content)
}

function Get-StateWorkspace {
    param([string]$Name)
    $file = Get-StateFile $Name
    if (-not (Test-Path -LiteralPath $file -PathType Leaf)) { return $null }
    foreach ($line in (Get-Content -LiteralPath $file)) {
        if ($line.StartsWith('workspace=')) { return $line.Substring('workspace='.Length) }
    }
    return $null
}

# Folder holding the installed copy of this script and the launcher.
function Get-DataDir {
    $base = if ($env:LOCALAPPDATA) { $env:LOCALAPPDATA } elseif ($env:XDG_DATA_HOME) { $env:XDG_DATA_HOME } else { Join-Path $env:USERPROFILE 'AppData\Local' }
    return (Join-Path $base 'vsccc')
}

# PowerShell executable for the generated launcher and shims: prefer PowerShell
# 7 (pwsh), fall back to Windows PowerShell, so 'install' works whichever one the
# machine has. The helper itself runs under either.
function Get-PowerShellExe {
    if (Get-Command pwsh -ErrorAction SilentlyContinue) { return 'pwsh' }
    return 'powershell'
}

# Explorer invokes the launcher with %V (the folder the menu was opened in) or
# %1 (a selected folder). The launcher runs the installed helper through
# PowerShell, in a new window, because the first 'up' prompts for the API key.
function Write-Launcher {
    param([string]$Dest)
    $body = @'
param([string]$Target)
$ErrorActionPreference = 'Stop'
$here = Split-Path -Parent $PSCommandPath
if (-not $Target) { exit 1 }
$isWorkspaceFile = (Test-Path -LiteralPath $Target -PathType Leaf) -and ($Target -match '(?i)\.code-workspace$')
if (-not (Test-Path -LiteralPath $Target -PathType Container) -and -not $isWorkspaceFile) {
    $Target = Split-Path -Parent $Target
}
$workdir = if (Test-Path -LiteralPath $Target -PathType Container) { $Target } else { Split-Path -Parent $Target }
$helper = Join-Path $here 'vsccc.ps1'
$cmdline = '-NoProfile -ExecutionPolicy Bypass -File "{0}" open "{1}"' -f $helper, $Target
Start-Process -FilePath '%PWSH%' -ArgumentList $cmdline -WorkingDirectory $workdir
'@
    $body = $body -replace '%PWSH%', (Get-PowerShellExe)
    # File.WriteAllText defaults to UTF-8 without a BOM and works on PowerShell
    # 5.1 too, unlike Set-Content -Encoding utf8NoBOM which needs PowerShell 7.
    [System.IO.File]::WriteAllText($Dest, $body, (New-Object System.Text.UTF8Encoding($false)))
}

function Write-ExplorerMenu {
    param([string]$Launcher)
    $ps = Get-PowerShellExe
    $root = 'HKCU:\Software\Classes\Directory\shell\VSCCCSandbox'
    New-Item -Path $root -Force | Out-Null
    New-ItemProperty -Path $root -Name '(Default)' -Value 'Open in VSCCC Sandbox' -PropertyType String -Force | Out-Null
    New-ItemProperty -Path $root -Name 'Icon' -Value 'shell32.dll,14' -PropertyType String -Force | Out-Null
    New-Item -Path "$root\command" -Force | Out-Null
    New-ItemProperty -Path "$root\command" -Name '(Default)' -PropertyType String -Force `
        -Value "$ps -NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$Launcher`" `"%1`""
    # Also offer it on a folder inside an already-open window (background).
    $bg = 'HKCU:\Software\Classes\Directory\Background\shell\VSCCCSandbox'
    New-Item -Path $bg -Force | Out-Null
    New-ItemProperty -Path $bg -Name '(Default)' -Value 'Open in VSCCC Sandbox' -PropertyType String -Force | Out-Null
    New-ItemProperty -Path $bg -Name 'Icon' -Value 'shell32.dll,14' -PropertyType String -Force | Out-Null
    New-Item -Path "$bg\command" -Force | Out-Null
    New-ItemProperty -Path "$bg\command" -Name '(Default)' -PropertyType String -Force `
        -Value "$ps -NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$Launcher`" `"%V`""
    # Offer "Open with VSCCC" only for .code-workspace files.
    $ws = 'HKCU:\Software\Classes\SystemFileAssociations\.code-workspace\shell\VSCCCWorkspace'
    New-Item -Path $ws -Force | Out-Null
    New-ItemProperty -Path $ws -Name '(Default)' -Value 'Open with VSCCC' -PropertyType String -Force | Out-Null
    New-ItemProperty -Path $ws -Name 'Icon' -Value 'shell32.dll,14' -PropertyType String -Force | Out-Null
    New-Item -Path "$ws\command" -Force | Out-Null
    New-ItemProperty -Path "$ws\command" -Name '(Default)' -PropertyType String -Force `
        -Value "$ps -NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$Launcher`" `"%1`""
}

# Folder on PATH that holds the 'vsccc' command shim.
function Get-BinDir {
    return (Join-Path (Get-DataDir) 'bin')
}

# Read the user's Path without expanding %VAR% references, so writing it back
# does not clobber them. Machine and user Path are separate registry values.
function Get-UserPath {
    $value = Get-ItemProperty -Path 'HKCU:\Environment' -Name Path -ErrorAction SilentlyContinue
    if ($null -eq $value) { return '' }
    return [string]$value.Path
}

function Set-UserPath {
    param([string]$Value)
    if (-not (Test-Path -LiteralPath 'HKCU:\Environment')) {
        New-Item -Path 'HKCU:\Environment' -Force | Out-Null
    }
    New-ItemProperty -Path 'HKCU:\Environment' -Name Path -Value $Value -PropertyType ExpandString -Force | Out-Null
    # Broadcast WM_SETTINGCHANGE so new shells see it without a re-login.
    if (-not ('Win32.NativeMethods' -as [type])) {
        Add-Type -Namespace Win32 -Name NativeMethods -MemberDefinition @'
[System.Runtime.InteropServices.DllImport("user32.dll", SetLastError = true, CharSet = System.Runtime.InteropServices.CharSet.Auto)]
public static extern System.IntPtr SendMessageTimeout(System.IntPtr hWnd, uint Msg, System.UIntPtr wParam, string lParam, uint fuFlags, uint uTimeout, out System.UIntPtr lpdwResult);
'@
    }
    $result = [System.UIntPtr]::Zero
    [void][Win32.NativeMethods]::SendMessageTimeout([System.IntPtr]0xffff, 0x1A, [System.UIntPtr]::Zero, 'Environment', 2, 5000, [ref]$result)
}

# 'vsccc.cmd' is what cmd.exe and Explorer resolve from PATH; PowerShell also
# finds the .ps1 next to it when called as 'vsccc'.
function Write-CmdShim {
    param([string]$Dest, [string]$Helper)
    $body = @"
@echo off
%PWSH% -NoProfile -ExecutionPolicy Bypass -File "%HELPER%" %*
"@
    $body = $body -replace '%PWSH%', (Get-PowerShellExe) -replace '%HELPER%', $Helper
    Set-Content -LiteralPath $Dest -Value $body -Encoding ascii
}

function Install-PathShim {
    param([string]$Data)
    $bin = Get-BinDir
    New-Item -ItemType Directory -Force -Path $bin | Out-Null
    Write-CmdShim (Join-Path $bin 'vsccc.cmd') (Join-Path $Data 'vsccc.ps1')
    $userPath = Get-UserPath
    $parts = @($userPath -split ';' | Where-Object { $_ -ne '' })
    if ($parts -notcontains $bin) {
        $joined = if ($userPath -and $userPath.TrimEnd(';')) { "$($userPath.TrimEnd(';'));$bin" } else { $bin }
        Set-UserPath $joined
        Write-Host "vsccc: added $bin to the user Path"
    } else {
        Write-Host "vsccc: $bin is already on the user Path"
    }
}

function Remove-PathShim {
    $bin = Get-BinDir
    $userPath = Get-UserPath
    if ($userPath) {
        $kept = @($userPath -split ';' | Where-Object { $_ -ne '' -and $_ -ne $bin })
        if ($kept.Count -ne @($userPath -split ';' | Where-Object { $_ -ne '' }).Count) {
            Set-UserPath ($kept -join ';')
            Write-Host "vsccc: removed $bin from the user Path"
        }
    }
}

function Install-Menu {
    $src = $PSCommandPath
    $data = Get-DataDir
    New-Item -ItemType Directory -Force -Path $data | Out-Null
    $dest = Join-Path $data 'vsccc.ps1'
    if ($src -and (Test-Path -LiteralPath $src)) {
        # Re-running install from the installed copy is how an update is applied
        # after a newer helper is downloaded, but copying the file onto itself
        # fails.
        if ([System.IO.Path]::GetFullPath($src) -ne [System.IO.Path]::GetFullPath($dest)) {
            Copy-Item -LiteralPath $src -Destination $dest -Force
        }
    } else {
        # Piped from the web (Invoke-Expression), so there is no file on disk to
        # copy: fetch the script from the release instead.
        $url = if ($fromUrl) { $fromUrl } else {
            "https://github.com/harindaka/sbx-vscode-commandcode/releases/download/v$($kitRef -replace '.*:','')/vsccc.ps1"
        }
        Write-Host "vsccc: downloading $url"
        $tmp = [System.IO.Path]::GetTempFileName()
        try {
            # -OutFile keeps the download byte-for-byte; Invoke-RestMethod strips
            # the trailing newline.
            Invoke-WebRequest -Uri $url -OutFile $tmp -UseBasicParsing | Out-Null
        } catch {
            Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
            Write-Err "vsccc: could not download $url"
            Write-Err "vsccc: download vsccc.ps1 and run it, or pass --from URL"
            exit 1
        }
        if (-not (Select-String -LiteralPath $tmp -Pattern 'function Install-Menu' -Quiet)) {
            Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
            Write-Err "vsccc: $url does not look like a vsccc.ps1 script"
            exit 1
        }
        Copy-Item -LiteralPath $tmp -Destination $dest -Force
        Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
    }
    $launcher = Join-Path $data 'open-in-sandbox.ps1'
    Write-Launcher $launcher
    Write-ExplorerMenu $launcher
    Install-PathShim $data
    Write-Host "vsccc: added 'Open in VSCCC Sandbox' to the Explorer context menu"
    Write-Host "vsccc: added 'Open with VSCCC' for .code-workspace files"
    Write-Host "vsccc: right-click a folder (or its empty background) to use it"
}

# cmd.exe re-reads the batch shim it is running after the helper exits, so
# deleting the data directory while 'bin\vsccc.cmd' is still executing makes cmd
# print "The system cannot find the path specified." Remove it from a detached
# process that outlives this one instead, so the shim is gone by then.
function Remove-DataDirDetached {
    param([string]$Path)
    $script = "Start-Sleep -Seconds 2`nRemove-Item -LiteralPath '$($Path -replace "'", "''")' -Recurse -Force -ErrorAction SilentlyContinue"
    $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($script))
    Start-Process -FilePath (Get-PowerShellExe) -WindowStyle Hidden `
        -ArgumentList '-NoProfile', '-NonInteractive', '-WindowStyle', 'Hidden', '-EncodedCommand', $encoded
}

function Uninstall-Menu {
    Remove-Item -Path 'HKCU:\Software\Classes\Directory\shell\VSCCCSandbox' -Recurse -Force -ErrorAction SilentlyContinue
    Remove-Item -Path 'HKCU:\Software\Classes\Directory\Background\shell\VSCCCSandbox' -Recurse -Force -ErrorAction SilentlyContinue
    Remove-Item -Path 'HKCU:\Software\Classes\SystemFileAssociations\.code-workspace\shell\VSCCCWorkspace' -Recurse -Force -ErrorAction SilentlyContinue
    Remove-PathShim
    $data = Get-DataDir
    if (Test-Path -LiteralPath $data) {
        Remove-DataDirDetached $data
        Write-Host "vsccc: removing $data"
    }
    Write-Host "vsccc: removed the Explorer context menu entry"
}

function Show-Usage {
    $lines = @(Get-Content -LiteralPath $PSCommandPath)
    $out = [System.Collections.Generic.List[string]]::new()
    for ($i = 1; $i -lt $lines.Count; $i++) {
        $line = $lines[$i]
        if (-not $line.StartsWith('#')) { break }
        $line = $line -replace '^#', ''
        $line = $line -replace '^ ', ''
        $out.Add($line)
    }
    Write-Output ($out -join "`n")
    exit 2
}

# 'open' behaves like 'up NAME WORKSPACE', with NAME derived from the target
# directory or .code-workspace file unless --name is given.
if ($cmd -eq 'open') {
    $target = if ($positional.Count -ge 2) { $positional[1] } else { (Get-Location).Path }
    if (Test-Path -LiteralPath $target -PathType Container) {
        $workspace = (Resolve-Path -LiteralPath $target).Path
        if ($nameFlagSet) {
            $name = $nameFlag
        } else {
            $name = Get-SandboxName $workspace
        }
        $cmd = 'up'
    } elseif (Test-IsWorkspaceFile $target) {
        $plan = Get-WorkspaceMountPlan $target
        $workspaceFile = $plan.WorkspaceFile
        $workspaceRoots = @($plan.Roots)
        $workspaceMode = $true
        if ($nameFlagSet) {
            $name = $nameFlag
            $nameExplicit = $true
        } else {
            $name = Get-WorkspaceSandboxName $workspaceFile
            $nameExplicit = $false
        }
        $cmd = 'up'
    } else {
        Write-Err "vsccc: not a directory or .code-workspace file: $target"
        exit 2
    }
}

# 'up NAME FILE.code-workspace' uses the same workspace-file mode. NAME is
# explicit here because it was supplied as the positional argument.
if ($cmd -eq 'up' -and (Test-IsWorkspaceFile $workspace)) {
    $plan = Get-WorkspaceMountPlan $workspace
    $workspaceFile = $plan.WorkspaceFile
    $workspaceRoots = @($plan.Roots)
    $workspaceMode = $true
    $nameExplicit = $true
}

if ($cmd -in @('up', 'down', 'rm', 'ls')) {
    if (-not (Get-Command sbx -ErrorAction SilentlyContinue)) {
        Write-Err "vsccc: the 'sbx' CLI is not on PATH"
        Write-Err "vsccc: install Docker Sandboxes, then sign in with 'sbx login'"
        Write-Err "vsccc: see the Prerequisites section of the README for details"
        exit 2
    }
}

switch ($cmd) {
    'up' {
        # --api-key means "here is a new key": always take the one supplied now
        # and overwrite the stored value, for creation or rotation. A bare 'up'
        # reuses a stored key, and prompts only when none is configured yet.
        $needKey = $apiKey -or (-not (Test-SecretStored))
        if ($needKey) {
            if (-not (Set-ApiKey)) { exit 1 }
        }
        # A derived workspace-file name that already belongs to a different
        # workspace file (or an unknown sandbox) gets a numeric suffix instead
        # of colliding with or destroying that sandbox.
        if ($workspaceMode -and -not $nameExplicit) {
            $baseName = $name
            $suffix = 2
            while (Test-SandboxExists $name) {
                $existingWs = Get-StateWorkspace $name
                if ($existingWs -and ($existingWs -ieq $workspaceFile)) { break }
                $name = "$baseName-$suffix"
                $suffix++
            }
        }
        $desiredState = ''
        if ($workspaceMode) {
            $desiredState = Get-StateContent 'workspace' $workspaceFile $workspaceRoots
        }
        $existed = Test-SandboxExists $name
        $needRecreate = $false
        if ($workspaceMode -and $existed) {
            if ($nameExplicit) {
                if (-not (Test-StateMatches $name $desiredState)) { $needRecreate = $true }
            } else {
                $existingWs = Get-StateWorkspace $name
                if ($existingWs -and ($existingWs -ieq $workspaceFile) -and (-not (Test-StateMatches $name $desiredState))) {
                    $needRecreate = $true
                }
            }
        }
        # --local-kit and --docker-base only take effect when the sandbox is
        # created. Attaching cannot apply them, so fail instead of ignoring them.
        if ($existed -and -not $needRecreate) {
            $createOnly = @()
            if ($localKit) { $createOnly += '--local-kit' }
            if ($dockerBase) { $createOnly += '--docker-base' }
            if ($createOnly.Count -gt 0) {
                $verb = if ($createOnly.Count -eq 1) { 'applies' } else { 'apply' }
                Write-Err "vsccc: '$name' already exists; $($createOnly -join ' ') only $verb when the sandbox is created"
                Write-Err "vsccc: remove it with 'vsccc rm $name' to recreate it"
                exit 1
            }
            # The proxy re-reads the stored key on every request, so an update
            # applies to the running sandbox without a restart. Rotating is a
            # pure update, so stop here instead of relaunching VS Code.
            if ($apiKey) {
                Write-Host "vsccc: rotated the Command Code API key for '$name'"
                exit 0
            }
        } else {
            if ($needRecreate) {
                Write-Host "vsccc: recreating '$name' with updated mounts"
                & sbx rm --force $name
                $rmExit = $LASTEXITCODE
                if ($rmExit -ne 0) { exit $rmExit }
            }
            # Authorize the key. The approval lives in credentials.yaml and is
            # only read when the sandbox is created, so it must exist by now.
            if (-not (Test-BindingPresent)) {
                if (-not (Add-Binding)) { exit 1 }
            }
        }
        # A local checkout is not governed by kit.allowedSources.
        if (-not $localKit) { Confirm-AllowedSource $kitRef }
        $kitArgs = @()
        if ($dockerBase) {
            $kitArgs = @('--kit-arg', "baseImage=$shellDockerImage")
        }
        if ($workspaceMode) {
            $primary = $workspaceRoots[0]
            $rootArgs = @($workspaceRoots)
            try {
                Push-Location -LiteralPath $primary
                # One launch creates the sandbox or attaches to it. Workspace
                # paths are mounted only on create; attaching keeps the original
                # mounts.
                if ($existed -and -not $needRecreate) {
                    & sbx run -d --name $name $kitRef @kitArgs
                } else {
                    & sbx run -d --name $name $kitRef @rootArgs @kitArgs
                }
                $runExit = $LASTEXITCODE
            } finally {
                Pop-Location
            }
            if ($runExit -ne 0) { exit $runExit }
            if (-not $existed -or $needRecreate) {
                Write-StateFile $name $desiredState
            }
            Open-VSCode $name $workspaceFile
            exit 0
        }
        $resolved = (Resolve-Path -LiteralPath $workspace).Path
        # One launch creates the sandbox or attaches to it. Running from the
        # requested workspace mounts it on create; an existing sandbox keeps the
        # workspace it was created with, so reconnect works from any directory
        # (sbx rejects a new workspace path on attach).
        try {
            Push-Location -LiteralPath $resolved
            & sbx run -d --name $name $kitRef @kitArgs
            $runExit = $LASTEXITCODE
        } finally {
            Pop-Location
        }
        if ($runExit -ne 0) { exit $runExit }
        if (-not $existed) {
            $folderState = Get-StateContent -Kind 'folder' -Workspace $resolved -Mounts @($resolved)
            Write-StateFile $name $folderState
        }
        $folder = Get-SandboxFolder $name
        if (-not $folder) { $folder = $fallbackFolder }
        Open-VSCode $name $folder
    }
    'down' {
        & sbx stop $name
        exit $LASTEXITCODE
    }
    'rm' {
        & sbx rm --force $name
        $rmExit = $LASTEXITCODE
        if ($rmExit -eq 0) {
            $stateFile = Get-StateFile $name
            if (Test-Path -LiteralPath $stateFile -PathType Leaf) {
                Remove-Item -LiteralPath $stateFile -Force -ErrorAction SilentlyContinue
            }
        }
        exit $rmExit
    }
    'ls' {
        & sbx ls
        exit $LASTEXITCODE
    }
    'install' {
        Install-Menu
    }
    'uninstall' {
        Uninstall-Menu
    }
    default {
        Show-Usage
    }
}

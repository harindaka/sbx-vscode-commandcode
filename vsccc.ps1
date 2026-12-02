#!/usr/bin/env pwsh
# Start, stop, or remove a sandbox from this kit for the current directory.
#
# Usage:
#   ./vsccc.ps1 up [--api-key] [--docker-base] [--local-kit PATH] [NAME] [WORKSPACE]
#   ./vsccc.ps1 down [NAME]
#   ./vsccc.ps1 rm [NAME]
#   ./vsccc.ps1 ls
#
# 'up' is idempotent: one launch creates the sandbox or attaches to it (and
# starts it if it is stopped), then connects VS Code Desktop with the sandbox's
# workspace open.
#
# Defaults: NAME=command-code-agent, WORKSPACE=$PWD,
#           KIT=ghcr.io/harindaka/sbx-vscode-commandcode:0.1.8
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

$kitRef = 'ghcr.io/harindaka/sbx-vscode-commandcode:0.1.8'
$defaultName = 'command-code-agent'
$fallbackFolder = '/home/agent/workspace'
$shellDockerImage = 'docker.io/sbx/shell-docker-image:latest'

function Write-Err {
    param([string]$Message)
    [Console]::Error.WriteLine($Message)
}

$dockerBase = $false
$localKit = $false
$apiKey = $false
$positional = [System.Collections.Generic.List[string]]::new()
for ($i = 0; $i -lt $args.Count; $i++) {
    $arg = $args[$i]
    if ($arg -eq '--api-key') {
        $apiKey = $true
    } elseif ($arg -eq '--docker-base') {
        $dockerBase = $true
    } elseif ($arg -eq '--local-kit') {
        if ($i + 1 -ge $args.Count) {
            Write-Err 'vsccc.ps1: --local-kit needs a path to a local kit'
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

# Read the workspace path the kit linked /home/agent/workspace to. It equals
# the host path on Windows bind mounts, so VS Code opens the real folder.
function Get-SandboxFolder {
    param([string]$Name)
    $out = & sbx exec -- $Name readlink -f /home/agent/workspace 2>$null
    if ($LASTEXITCODE -ne 0) { return $null }
    $line = @($out) | Select-Object -First 1
    if ($null -eq $line -or "$line".Trim() -eq '') { return $null }
    return "$line".Trim()
}

function Test-SandboxExists {
    param([string]$Name)
    $lines = & sbx ls -q 2>$null
    if ($LASTEXITCODE -ne 0) { return $false }
    foreach ($line in @($lines)) {
        if ("$line".Trim() -eq $Name) { return $true }
    }
    return $false
}

function Test-SecretStored {
    $out = & sbx secret ls --service commandcode --json 2>$null
    if ($LASTEXITCODE -ne 0) { return $false }
    return (($out -join "`n") -match '"name"\s*:\s*"commandcode"')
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
        Write-Err 'vsccc.ps1: no key entered; the stored key is unchanged'
        return $false
    }
    # 'sbx secret set' prints its own prompt and status to stderr even when the
    # value arrives on stdin, so capture both streams and only surface them on
    # failure (where the diagnostic is the point).
    $out = $key | & sbx secret set commandcode --force 2>&1
    if ($LASTEXITCODE -ne 0) {
        if ($out) { Write-Err (($out | Out-String).TrimEnd()) }
        return $false
    }
    Write-Err 'vsccc.ps1: stored the Command Code API key'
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
        Write-Err 'vsccc.ps1: cannot locate a config directory for sbx credentials.yaml'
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

function Open-VSCode {
    param([string]$SbxName, [string]$Folder)
    if (-not (Get-Command code -ErrorAction SilentlyContinue)) {
        Write-Err "vsccc.ps1: the 'code' CLI is not on PATH"
        Write-Err "vsccc.ps1: in VS Code, run 'Shell Command: Install code command in PATH'"
        exit 2
    }
    # sbx setup ssh only configures Host *.sbx, so the sandbox name needs the suffix.
    # Workspace Trust is a client-side check, so it cannot be seeded from the kit.
    # This launch flag turns it off for the window we open, which skips the
    # "Do you trust the authors of this folder?" prompt.
    & code --disable-workspace-trust --remote "ssh-remote+$SbxName.sbx" $Folder
    $codeExit = $LASTEXITCODE
    exit $codeExit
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

if ($cmd -in @('up', 'down', 'rm', 'ls')) {
    if (-not (Get-Command sbx -ErrorAction SilentlyContinue)) {
        Write-Err "vsccc.ps1: the 'sbx' CLI is not on PATH"
        Write-Err "vsccc.ps1: install Docker Sandboxes, then sign in with 'sbx login'"
        Write-Err "vsccc.ps1: see the Prerequisites section of the README for details"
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
        # --local-kit and --docker-base only take effect when the sandbox is
        # created. Attaching cannot apply them, so fail instead of ignoring them.
        if (Test-SandboxExists $name) {
            $createOnly = @()
            if ($localKit) { $createOnly += '--local-kit' }
            if ($dockerBase) { $createOnly += '--docker-base' }
            if ($createOnly.Count -gt 0) {
                $verb = if ($createOnly.Count -eq 1) { 'applies' } else { 'apply' }
                Write-Err "vsccc.ps1: '$name' already exists; $($createOnly -join ' ') only $verb when the sandbox is created"
                Write-Err "vsccc.ps1: remove it with './vsccc.ps1 rm $name' to recreate it"
                exit 1
            }
            # The proxy re-reads the stored key on every request, so an update
            # applies to the running sandbox without a restart. Rotating is a
            # pure update, so stop here instead of relaunching VS Code.
            if ($apiKey) {
                Write-Host "vsccc.ps1: rotated the Command Code API key for '$name'"
                exit 0
            }
        } else {
            # Authorize the key. The approval lives in credentials.yaml and is
            # only read when the sandbox is created, so it must exist by now.
            if (-not (Test-BindingPresent)) {
                if (-not (Add-Binding)) { exit 1 }
            }
        }
        $resolved = (Resolve-Path -LiteralPath $workspace).Path
        $kitArgs = @()
        if ($dockerBase) {
            $kitArgs = @('--kit-arg', "baseImage=$shellDockerImage")
        }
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
        exit $LASTEXITCODE
    }
    'ls' {
        & sbx ls
        exit $LASTEXITCODE
    }
    default {
        Show-Usage
    }
}

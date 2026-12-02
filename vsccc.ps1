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
# Pass --api-key to 'up' to store the Command Code API key and authorize a new
# sandbox to use it, or to rotate the key when the named sandbox already exists
# (the proxy re-reads the stored key per request, so rotation needs no restart).
# The key is kept on the host and injected into requests by the sbx proxy, so
# processes inside the sandbox can never read it.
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
        if ($apiKey) {
            # 'up --api-key' on an existing sandbox rotates the key: the proxy
            # re-reads the stored secret on every request, so a new key takes
            # effect immediately without restarting or recreating the sandbox.
            if (Test-SandboxExists $name) {
                & sbx secret set commandcode --force
                if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
                Write-Host "vsccc.ps1: rotated the Command Code API key for '$name'"
                exit 0
            }
            # New sandbox: reuse a stored key instead of asking again.
            if (-not (Test-SecretStored)) {
                & sbx secret set commandcode
                if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
                if (-not (Test-SecretStored)) {
                    Write-Err 'vsccc.ps1: no Command Code API key was stored'
                    exit 2
                }
            }
            if (-not (Add-Binding)) { exit 1 }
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
        } else {
            # The API key is the only way in: the browser sign-in flow is not
            # provisioned, so a sandbox created without it cannot authenticate.
            if (-not (Test-SecretStored) -or -not (Test-BindingPresent)) {
                Write-Err 'vsccc.ps1: the Command Code API key is not configured'
                Write-Err "vsccc.ps1: run './vsccc.ps1 up --api-key' to store it and authorize it"
                exit 1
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

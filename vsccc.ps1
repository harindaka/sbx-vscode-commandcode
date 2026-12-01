#!/usr/bin/env pwsh
# Start, stop, or remove a sandbox from this kit for the current directory.
#
# Usage:
#   ./vsccc.ps1 up [--docker-base] [--local-kit PATH] [NAME] [WORKSPACE]
#   ./vsccc.ps1 down [NAME]
#   ./vsccc.ps1 rm [NAME]
#   ./vsccc.ps1 ls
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
$ErrorActionPreference = 'Stop'

$kitRef = 'ghcr.io/harindaka/sbx-vscode-commandcode:0.1.7'
$defaultName = 'command-code-agent'
$fallbackFolder = '/home/agent/workspace'
$shellDockerImage = 'docker.io/sbx/shell-docker-image:latest'

function Write-Err {
    param([string]$Message)
    [Console]::Error.WriteLine($Message)
}

$dockerBase = $false
$localKit = $false
$positional = [System.Collections.Generic.List[string]]::new()
for ($i = 0; $i -lt $args.Count; $i++) {
    $arg = $args[$i]
    if ($arg -eq '--docker-base') {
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

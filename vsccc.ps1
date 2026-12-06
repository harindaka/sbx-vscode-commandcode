#!/usr/bin/env pwsh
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
#           KIT=ghcr.io/harindaka/sbx-vscode-commandcode:0.2.6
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

$kitRef = 'ghcr.io/harindaka/sbx-vscode-commandcode:0.2.6'
$defaultName = 'command-code-agent'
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
$positional = [System.Collections.Generic.List[string]]::new()
for ($i = 0; $i -lt $args.Count; $i++) {
    $arg = $args[$i]
    if ($arg -eq '--api-key') {
        $apiKey = $true
    } elseif ($arg -eq '--docker-base') {
        $dockerBase = $true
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

# Sandbox name for a directory: 'vsccc-<slug>-<hash>'. The hash keeps projects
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
    return "vsccc-$slug-$hash"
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
if (-not (Test-Path -LiteralPath $Target -PathType Container)) {
    $Target = Split-Path -Parent $Target
}
$helper = Join-Path $here 'vsccc.ps1'
$cmdline = '-NoProfile -ExecutionPolicy Bypass -File "{0}" open "{1}"' -f $helper, $Target
Start-Process -FilePath '%PWSH%' -ArgumentList $cmdline -WorkingDirectory $Target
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

# 'open DIR' behaves like 'up NAME WORKSPACE', with NAME derived from the folder.
if ($cmd -eq 'open') {
    $target = if ($positional.Count -ge 2) { $positional[1] } else { (Get-Location).Path }
    if (-not (Test-Path -LiteralPath $target -PathType Container)) {
        Write-Err "vsccc: not a directory: $target"
        exit 2
    }
    $workspace = (Resolve-Path -LiteralPath $target).Path
    $name = Get-SandboxName $workspace
    $cmd = 'up'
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
        # --local-kit and --docker-base only take effect when the sandbox is
        # created. Attaching cannot apply them, so fail instead of ignoring them.
        if (Test-SandboxExists $name) {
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
            # Authorize the key. The approval lives in credentials.yaml and is
            # only read when the sandbox is created, so it must exist by now.
            if (-not (Test-BindingPresent)) {
                if (-not (Add-Binding)) { exit 1 }
            }
        }
        # A local checkout is not governed by kit.allowedSources.
        if (-not $localKit) { Confirm-AllowedSource $kitRef }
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

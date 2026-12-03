#!/usr/bin/env pwsh
# Publish this kit to an OCI registry with an automatic version bump, then
# create a GitHub release for the tag with the vsccc helper scripts attached so
# users can download them without cloning the repo.
#
# Usage:
#   ./publish.ps1 [patch|minor|major|X.Y.Z]
#
# Environment:
#   KIT_IMAGE       Registry reference without the tag
#                   (default: ghcr.io/harindaka/sbx-vscode-commandcode)
#   KIT_SIGN=1      Sign the pushed kit keylessly
#   DRY_RUN=1       Print the release plan and exit without changing anything
#   GH_TOKEN,
#   GITHUB_TOKEN    GitHub token for the release; defaults to the git credential
#                   helper for github.com (needs "Contents: write")
#   SKIP_RELEASE=1  Publish the kit and tag without creating a GitHub release
#   RELEASE_ONLY    Only (re)create the GitHub release for an existing tag,
#                   e.g. $env:RELEASE_ONLY = 'v0.1.4'; ./publish.ps1
#
# Requires a clean working tree, sbx login (or registry credentials), and a
# pushed/committed VERSION file.
$ErrorActionPreference = 'Stop'

function Write-Err {
    param([string]$Message)
    [Console]::Error.WriteLine($Message)
}

function Show-Usage {
    param([switch]$ToError)
    $text = @'
Publish this kit to an OCI registry with an automatic version bump, then create
a GitHub release for the tag with the vsccc helper scripts attached.

Usage:
  ./publish.ps1 [patch|minor|major|X.Y.Z]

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
                  e.g. $env:RELEASE_ONLY = 'v0.1.4'; ./publish.ps1
'@
    if ($ToError) {
        Write-Err $text
    } else {
        Write-Output $text
    }
}

function Resolve-LatestExtension {
    $payload = '{"filters":[{"criteria":[{"filterType":7,"value":"commandcode.commandcode-vscode"}]}],"flags":914}'
    $response = $null
    try {
        $response = Invoke-RestMethod -Method Post `
            -Uri 'https://marketplace.visualstudio.com/_apis/public/gallery/extensionquery' `
            -Headers @{ Accept = 'application/json;api-version=7.2-preview.1' } `
            -ContentType 'application/json' `
            -Body $payload `
            -TimeoutSec 30 `
            -ErrorAction Stop
    } catch {
        return $null
    }
    $version = $null
    $results = @($response.results)
    if ($results.Count -gt 0) {
        $extensions = @($results[0].extensions)
        if ($extensions.Count -gt 0) {
            $versions = @($extensions[0].versions)
            if ($versions.Count -gt 0) {
                $version = [string]$versions[0].version
            }
        }
    }
    if (-not $version -or $version -notmatch '^\d+\.\d+\.\d+$') { return $null }
    return $version
}

function Get-RegistryHost {
    param([string]$Image)
    $first = ($Image -split '/')[0]
    if ($first -match '[.:]' -or $first -eq 'localhost') { return $first }
    return 'docker.io'
}

# Docker stores per-registry helpers in the credHelpers map, falling back to the
# global credsStore. Parse the config instead of pattern-matching it.
function Get-CredentialHelper {
    param([string]$RegistryHost, [string]$ConfigPath)
    $config = $null
    try { $config = Get-Content -LiteralPath $ConfigPath -Raw | ConvertFrom-Json } catch { return '' }
    if ($config.credHelpers) {
        $property = $config.credHelpers.PSObject.Properties[$RegistryHost]
        if ($property -and $property.Value) { return [string]$property.Value }
    }
    if ($config.credsStore) { return [string]$config.credsStore }
    return ''
}

function Ensure-RegistryLogin {
    param([string]$RegistryHost)
    if ($env:DOCKER_AUTH_CONFIG) { return $true }
    $config = if ($env:DOCKER_CONFIG) {
        Join-Path $env:DOCKER_CONFIG 'config.json'
    } else {
        Join-Path $HOME '.docker/config.json'
    }
    if (Test-Path -LiteralPath $config) {
        $helper = Get-CredentialHelper $RegistryHost $config
        if ($helper) {
            if (-not (Get-Command "docker-credential-$helper" -ErrorAction SilentlyContinue)) {
                Write-Err "publish.ps1: credential helper docker-credential-$helper is not on PATH"
                return $false
            }
            $null = $RegistryHost | & "docker-credential-$helper" get 2>$null
            if ($LASTEXITCODE -eq 0) { return $true }
        } else {
            $raw = [System.IO.File]::ReadAllText($config)
            if ($raw.Contains("`"$RegistryHost`"") -or $raw.Contains("`"https://$RegistryHost`"")) { return $true }
        }
    }
    if (-not (Get-Command docker -ErrorAction SilentlyContinue)) {
        Write-Err "publish.ps1: docker CLI not found; skipping login for $RegistryHost"
        return $true
    }
    Write-Host "publish.ps1: not logged in to $RegistryHost"
    & docker login $RegistryHost
    return ($LASTEXITCODE -eq 0)
}

function Get-GitHubRepo {
    $url = & git remote get-url origin 2>$null
    if ($LASTEXITCODE -ne 0 -or -not $url) { return $null }
    $url = ("$url").Trim()
    if ($url -notmatch '^(https://github\.com/|git@github\.com:)') { return $null }
    $repo = ($url -replace '^.*github\.com[:/]', '' -replace '\.git$', '' -replace '/$', '')
    if ($repo -notmatch '^[^/]+/[^/]+$') { return $null }
    return $repo
}

function Get-GitHubToken {
    $token = ''
    if ($env:GH_TOKEN) {
        $token = $env:GH_TOKEN
    } elseif ($env:GITHUB_TOKEN) {
        $token = $env:GITHUB_TOKEN
    }
    if (-not $token) {
        $out = @('protocol=https', 'host=github.com', '') | & git credential fill 2>$null
        if ($LASTEXITCODE -eq 0) {
            foreach ($line in @($out)) {
                if ("$line" -match '^password=(.*)$') { $token = $Matches[1]; break }
            }
        }
    }
    return $token
}

function Invoke-GitHubApi {
    param([string]$Method, [string]$Path, [string]$Token, [string]$Body)
    $request = @{
        Method = $Method
        Uri = "https://api.github.com$Path"
        Headers = @{
            Authorization = "Bearer $Token"
            Accept = 'application/vnd.github+json'
            'X-GitHub-Api-Version' = '2022-11-28'
        }
        ErrorAction = 'Stop'
    }
    if ($Body) {
        $request.Body = $Body
        $request.ContentType = 'application/json'
    }
    return Invoke-RestMethod @request
}

# Create the GitHub release for a tag and attach the helper scripts, so users
# can download and run them without cloning the repo. Idempotent: an existing
# release is reused and previously attached assets are replaced.
function New-GitHubRelease {
    param([string]$Tag, [string]$Ref)
    $repo = Get-GitHubRepo
    if (-not $repo) {
        Write-Err 'publish.ps1: cannot derive a GitHub repo from the origin remote'
        return $false
    }
    $token = Get-GitHubToken
    if (-not $token) {
        Write-Err 'publish.ps1: no GitHub token; set GH_TOKEN/GITHUB_TOKEN or log in so the git credential helper can supply one'
        return $false
    }

    $notes = @'
Sandbox kit: `__REF__`

## Quick start

Download `vsccc.sh` (Linux/macOS) or `vsccc.ps1` (Windows) from this release
and install the `vsccc` command:

```sh
chmod +x vsccc.sh
./vsccc.sh install
```

```powershell
./vsccc.ps1 install
```

Then run it from the project you want to open in VS Code:

```sh
vsccc up
```

It creates the sandbox from `__REF__`, mounts the current directory, and connects
VS Code Desktop via Remote - SSH. See the kit README for prerequisites
(`sbx login`, `sbx setup ssh`, the `code` CLI, and the kit source allowlist).
'@
    $notes = $notes.Replace('__REF__', $Ref)

    $id = $null
    $existing = $null
    try { $existing = Invoke-GitHubApi GET "/repos/$repo/releases/tags/$Tag" $token } catch { $existing = $null }
    if ($existing -and $existing.id) {
        $id = $existing.id
        Write-Host "publish.ps1: GitHub release $Tag already exists"
    } else {
        $body = [ordered]@{
            tag_name = $Tag
            name = $Tag
            body = $notes
            draft = $false
            prerelease = $false
        } | ConvertTo-Json
        $created = $null
        try {
            $created = Invoke-GitHubApi POST "/repos/$repo/releases" $token $body
        } catch {
            Write-Err "publish.ps1: could not create the GitHub release for $Tag"
            return $false
        }
        if (-not $created -or -not $created.id) {
            Write-Err 'publish.ps1: GitHub release response did not include an id'
            return $false
        }
        $id = $created.id
        Write-Host "publish.ps1: created GitHub release $Tag"
    }

    foreach ($assetName in @('vsccc.sh', 'vsccc.ps1')) {
        $asset = $null
        try {
            $assets = Invoke-GitHubApi GET "/repos/$repo/releases/$id/assets" $token
            $asset = @($assets) | Where-Object { $_.name -eq $assetName } | Select-Object -First 1
        } catch {
            $asset = $null
        }
        if ($asset) {
            try { Invoke-GitHubApi DELETE "/repos/$repo/releases/assets/$($asset.id)" $token | Out-Null } catch { }
        }
        $upload = @{
            Method = 'Post'
            Uri = "https://uploads.github.com/repos/$repo/releases/$id/assets?name=$assetName"
            Headers = @{
                Authorization = "Bearer $token"
                Accept = 'application/vnd.github+json'
            }
            ContentType = 'text/plain'
            InFile = (Join-Path (Get-Location).Path $assetName)
            ErrorAction = 'Stop'
        }
        try {
            Invoke-RestMethod @upload | Out-Null
        } catch {
            Write-Err "publish.ps1: could not attach $assetName to the GitHub release"
            return $false
        }
        Write-Host "publish.ps1: attached $assetName to https://github.com/$repo/releases/tag/$Tag"
    }
    return $true
}

function Replace-Ref {
    param([string]$File, [string]$Old, [string]$New)
    $path = Join-Path (Get-Location).Path $File
    $text = [System.IO.File]::ReadAllText($path)
    if (-not $text.Contains($Old)) {
        Write-Err "publish.ps1: $File does not reference $Old"
        exit 1
    }
    [System.IO.File]::WriteAllText($path, $text.Replace($Old, $New))
}

# Pin the args.commandcodeVersion default in the staged spec, mirroring the awk
# pass in publish.sh: only the first default: under the top-level args: block.
function Set-ExtensionVersion {
    param([string]$File, [string]$Version)
    $raw = [System.IO.File]::ReadAllText($File)
    $nl = if ($raw.Contains("`r`n")) { "`r`n" } else { "`n" }
    $lines = $raw -split '\r?\n'
    $inArgs = $false
    $done = $false
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if (-not $inArgs -and $lines[$i] -match '^args:') {
            $inArgs = $true
            continue
        }
        if ($inArgs -and $lines[$i] -match '^    default:') {
            $lines[$i] = '    default: "' + $Version + '"'
            $done = $true
            break
        }
        if ($inArgs -and $lines[$i] -match '^\S') { $inArgs = $false }
    }
    if (-not $done) { return $false }
    [System.IO.File]::WriteAllText($File, ($lines -join $nl))
    return $true
}

$image = if ($env:KIT_IMAGE) { $env:KIT_IMAGE } else { 'ghcr.io/harindaka/sbx-vscode-commandcode' }
$bumpArg = if ($args.Count -ge 1) { [string]$args[0] } else { 'patch' }
$dryRun = $env:DRY_RUN -eq '1'

switch ($bumpArg) {
    '-h' { Show-Usage; exit 0 }
    '--help' { Show-Usage; exit 0 }
    'help' { Show-Usage; exit 0 }
}

if ($PSScriptRoot) { Set-Location -LiteralPath $PSScriptRoot }

if (-not (Get-Command sbx -ErrorAction SilentlyContinue)) {
    Write-Err 'publish.ps1: sbx is not on PATH'
    exit 2
}
$null = & git rev-parse --is-inside-work-tree 2>$null
if ($LASTEXITCODE -ne 0) {
    Write-Err 'publish.ps1: not a git repository'
    exit 2
}

# Recreate just the GitHub release for an already published tag.
$releaseOnly = $env:RELEASE_ONLY
if ($releaseOnly) {
    if ($releaseOnly -notmatch '^v\d+\.\d+\.\d+$') {
        Write-Err 'publish.ps1: RELEASE_ONLY must be a tag like vX.Y.Z'
        exit 2
    }
    $null = & git rev-parse -q --verify "refs/tags/$releaseOnly" 2>$null
    if ($LASTEXITCODE -ne 0) {
        Write-Err "publish.ps1: tag $releaseOnly does not exist"
        exit 1
    }
    if ($dryRun) {
        $repo = Get-GitHubRepo
        if (-not $repo) { $repo = '<unknown>' }
        Write-Host 'publish.ps1: dry run (release only)'
        Write-Host "  repo:     $repo"
        Write-Host "  tag:      $releaseOnly"
        Write-Host '  assets:   vsccc.sh vsccc.ps1'
        exit 0
    }
    if (-not (New-GitHubRelease $releaseOnly "${image}:$($releaseOnly -replace '^v', '')")) { exit 1 }
    exit 0
}

# Allow the release-managed files to be dirty; everything else must be committed.
$status = @(& git status --porcelain --untracked-files=all)
if ($LASTEXITCODE -ne 0) {
    Write-Err 'publish.ps1: could not read the git status'
    exit 1
}
$dirty = @($status | Where-Object { $_ -notmatch '^(\?\?|A |M | M|MM) (VERSION|publish\.sh|publish\.ps1)$' })
if ($dirty.Count -gt 0) {
    Write-Err 'publish.ps1: working tree is not clean; commit or stash first:'
    Write-Err ($dirty -join "`n")
    exit 1
}

if (-not (Test-Path -LiteralPath 'VERSION')) {
    Write-Err 'publish.ps1: VERSION file is missing'
    exit 1
}
$current = (Get-Content -LiteralPath 'VERSION' -Raw) -replace '\s', ''
if ($current -notmatch '^\d+\.\d+\.\d+$') {
    Write-Err "publish.ps1: invalid VERSION '$current'"
    exit 1
}

if ($bumpArg -match '^\d+\.\d+\.\d+$') {
    $new = $bumpArg
} else {
    $parts = $current -split '\.'
    $major = [int]$parts[0]
    $minorPart = [int]$parts[1]
    $patchPart = [int]$parts[2]
    switch ($bumpArg) {
        'major' { $major += 1; $minorPart = 0; $patchPart = 0 }
        'minor' { $minorPart += 1; $patchPart = 0 }
        'patch' { $patchPart += 1 }
        default {
            Write-Err "publish.ps1: unknown bump '$bumpArg'"
            Show-Usage -ToError
            exit 2
        }
    }
    $new = "$major.$minorPart.$patchPart"
}

$tag = "v$new"
$ref = "${image}:$new"

$null = & git rev-parse -q --verify "refs/tags/$tag" 2>$null
if ($LASTEXITCODE -eq 0) {
    Write-Err "publish.ps1: tag $tag already exists"
    exit 1
}

$oldRef = "ghcr.io/harindaka/sbx-vscode-commandcode:$current"

$extensionVersion = Resolve-LatestExtension
if (-not $extensionVersion) {
    Write-Err 'publish.ps1: could not resolve the latest Command Code extension version'
    exit 1
}

if ($dryRun) {
    $repo = Get-GitHubRepo
    if (-not $repo) { $repo = '<unknown>' }
    $release = if ($env:SKIP_RELEASE -eq '1') { 'skipped' } else { 'with vsccc.sh, vsccc.ps1' }
    Write-Host 'publish.ps1: dry run'
    Write-Host "  version:   $current -> $new"
    Write-Host "  artifact:  $ref"
    Write-Host "  tag:       $tag"
    Write-Host "  extension: $extensionVersion (latest)"
    Write-Host "  release:   $repo $release"
    exit 0
}

if (-not (Ensure-RegistryLogin (Get-RegistryHost $image))) { exit 1 }

if ($new -ne $current) {
    [System.IO.File]::WriteAllText((Join-Path (Get-Location).Path 'VERSION'), "$new`n")
    Replace-Ref 'vsccc.sh' $oldRef $ref
    Replace-Ref 'vsccc.ps1' $oldRef $ref
    Replace-Ref 'README.md' $oldRef $ref
}

& sbx kit validate .
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }

$dist = Join-Path (Get-Location).Path 'dist'
if (Test-Path -LiteralPath $dist) { Remove-Item -LiteralPath $dist -Recurse -Force }
New-Item -ItemType Directory -Path $dist | Out-Null
Copy-Item -LiteralPath @('spec.yaml', 'README.md', 'LICENSE') -Destination $dist
Copy-Item -LiteralPath 'files' -Destination $dist -Recurse

$spec = Join-Path $dist 'spec.yaml'
if (-not (Set-ExtensionVersion $spec $extensionVersion)) {
    Write-Err 'publish.ps1: could not pin the extension version in dist/spec.yaml'
    exit 1
}
Write-Host "publish.ps1: extension pinned to $extensionVersion"

& sbx kit validate dist
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }

Write-Host 'publish.ps1: artifact contents:'
$distPath = (Resolve-Path -LiteralPath $dist).Path
Get-ChildItem -LiteralPath $distPath -Recurse -File | ForEach-Object {
    $_.FullName.Substring($distPath.Length + 1).Replace('\', '/')
} | Sort-Object | ForEach-Object { Write-Host "  $_" }

$null = & git ls-files --error-unmatch VERSION 2>$null
$tracked = $LASTEXITCODE -eq 0
if ($new -ne $current -or -not $tracked) {
    & git add VERSION vsccc.sh vsccc.ps1 README.md
    if ($LASTEXITCODE -ne 0) {
        Write-Err 'publish.ps1: could not stage the release files'
        exit 1
    }
    & git commit -m "release: $tag"
    if ($LASTEXITCODE -ne 0) {
        Write-Err 'publish.ps1: could not commit the release'
        exit 1
    }
}

Write-Host "publish.ps1: pushing $ref"
if ($env:KIT_SIGN -eq '1') {
    & sbx kit push dist $ref --sign
} else {
    & sbx kit push dist $ref
}
if ($LASTEXITCODE -ne 0) {
    Write-Err "publish.ps1: push failed; the release commit for $tag is local only."
    Write-Err "publish.ps1: retry with: ./publish.ps1 $new"
    exit 1
}

& git tag -a $tag -m "Release $tag"
if ($LASTEXITCODE -ne 0) {
    Write-Err "publish.ps1: could not tag $tag"
    exit 1
}
& git push origin HEAD
if ($LASTEXITCODE -ne 0) {
    Write-Err 'publish.ps1: could not push HEAD'
    exit 1
}
& git push origin $tag
if ($LASTEXITCODE -ne 0) {
    Write-Err "publish.ps1: could not push $tag"
    exit 1
}

Write-Host "publish.ps1: published $ref and pushed $tag"

if ($env:SKIP_RELEASE -eq '1') {
    Write-Host 'publish.ps1: SKIP_RELEASE=1; not creating a GitHub release'
} elseif (-not (New-GitHubRelease $tag $ref)) {
    Write-Err 'publish.ps1: kit and tag are published, but the GitHub release failed.'
    Write-Err "publish.ps1: retry with: `$env:RELEASE_ONLY = '$tag'; ./publish.ps1"
    exit 1
}

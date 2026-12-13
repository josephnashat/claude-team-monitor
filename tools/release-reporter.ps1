param(
    [Parameter(Mandatory)][string]$Version,
    [switch]$NoPush,
    [switch]$NoPublish,
    [string]$ZipPath
)
# Releases a reporter version for the approved self-update (run by Joe, or Claude on Joe's PC):
#   .\tools\release-reporter.ps1 -Version 1.3.0
# checks reporter\ClaudeMonitor.psm1 declares that version and the working tree is clean, creates
# and pushes git tag reporter-v<version>, downloads the tag's zip from GitHub (retrying for up to
# 60 s while GitHub builds it), then publishes the version and SHA-256 straight to the database
# (the same row Setup -> Reporter updates -> Publish writes) through the linked Supabase CLI, so the
# PCs pick it up on their next poll. -NoPublish only prints the values to enter in Setup by hand.
#
# Dry run (no tag, no push, no download; the tests never run this script):
#   .\tools\release-reporter.ps1 -Version 1.3.0 -NoPush -ZipPath C:\path\to\some.zip
# checks the declared version and prints the SHA-256 of the given local zip.
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $repo 'reporter\Update.psm1') -Force

if (-not (Test-ReleaseVersion $Version)) { throw "Version must look like 1.2.3, got '$Version'." }
$declared = Get-DeclaredVersion (Join-Path $repo 'reporter\ClaudeMonitor.psm1')
if ($declared -cne $Version) { throw "reporter\ClaudeMonitor.psm1 declares version '$declared', not '$Version'. Bump `$script:ReporterVersion and commit first." }

if ($NoPush) {
    if (-not $ZipPath) { throw '-NoPush needs -ZipPath <local zip> to hash.' }
    if (-not (Test-Path -LiteralPath $ZipPath -PathType Leaf)) { throw "No file at $ZipPath." }
    Write-Host 'Dry run: no tag created or pushed.'
    Write-Host "Version: $Version"
    Write-Host ('SHA-256: ' + (Get-FileSha256 $ZipPath))
    exit 0
}

$tag = 'reporter-v' + $Version
Push-Location $repo
try {
    $dirty = & git status --porcelain
    if ($LASTEXITCODE -ne 0) { throw 'git status failed.' }
    if ($dirty) { throw 'The working tree has uncommitted changes: commit or stash them first.' }
    # git writes progress to stderr; with 'Stop' (and output captured) PowerShell 5.1 would treat
    # that as a failure, so only the exit codes decide here.
    $ErrorActionPreference = 'Continue'
    & git tag $tag 2>&1 | ForEach-Object { "$_" }
    if ($LASTEXITCODE -ne 0) { throw "git tag $tag failed (does the tag already exist?)." }
    & git push origin $tag 2>&1 | ForEach-Object { "$_" }
    if ($LASTEXITCODE -ne 0) { throw "git push origin $tag failed." }
    $ErrorActionPreference = 'Stop'
} finally {
    Pop-Location
}

$url = Get-ReleaseUrl $Version
$zip = Join-Path ([IO.Path]::GetTempPath()) ($tag + '-' + [guid]::NewGuid().ToString('N') + '.zip')
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
$ProgressPreference = 'SilentlyContinue'
$deadline = (Get-Date).AddSeconds(60)
try {
    while ($true) {
        try {
            Invoke-WebRequest -Uri $url -OutFile $zip -UseBasicParsing -TimeoutSec 60
            break
        } catch {
            if ((Get-Date) -ge $deadline) { throw "Could not download $url within 60 s: $($_.Exception.Message)" }
            Start-Sleep -Seconds 5
        }
    }
    $sha = (Get-FileSha256 $zip).ToLowerInvariant()
    if ($sha -notmatch '^[0-9a-f]{64}$') { throw "Unexpected SHA-256 '$sha'." }
    Write-Host "Tag $tag pushed."
    Write-Host "Version: $Version"
    Write-Host "SHA-256: $sha"
    if ($NoPublish) {
        Write-Host 'Not published: enter these in the dashboard (Setup -> Reporter updates).'
    } else {
        # Both values are checked above (x.y.z and 64 hex characters), so they are safe inside the SQL.
        $sql = "insert into public.reporter_release (id, version, sha256, published_at, published_by) " +
               "values (1, '$Version', '$sha', now(), null) on conflict (id) do update set " +
               "version = excluded.version, sha256 = excluded.sha256, published_at = excluded.published_at, " +
               "published_by = excluded.published_by returning version, sha256"
        Push-Location $repo
        try { & npx.cmd supabase db query --remote --yes $sql } finally { Pop-Location }
        if ($LASTEXITCODE -ne 0) { throw 'Publishing to the database failed: enter the values above in Setup -> Reporter updates.' }
        Write-Host 'Published: the PCs will update on their next check (within a minute or so).'
    }
} finally {
    Remove-Item -LiteralPath $zip -Force -ErrorAction SilentlyContinue
}

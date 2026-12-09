# Resolve the official bundle once for every architecture in this workflow run.
[CmdletBinding()]
param(
    [string] $Version,
    [string] $BundleURL,
    [string] $OutputPath = './resolved/official-msix.json',
    [string] $Repository = $env:GITHUB_REPOSITORY
)
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/OfficialRelease.ps1"
Import-Module (New-Module -Name OfficialMsixResolver -ScriptBlock {
    param($BuilderPath)
    . $BuilderPath
} -ArgumentList (Join-Path $PSScriptRoot 'Build-Msi.ps1')) -Force
$path = [IO.Path]::GetFullPath($OutputPath)
$null = New-Item -ItemType Directory -Path (Split-Path $path -Parent) -Force
$selection = Get-OfficialMsixSelection -Version $Version -BundleURL $BundleURL -CacheDirectory (Join-Path (Split-Path $path -Parent) 'checksum-cache')
$commit = (git rev-parse HEAD).Trim()
if ($LASTEXITCODE -ne 0 -or $commit -notmatch '^[0-9a-f]{40}$') { throw 'Cannot identify the automation commit.' }
if (-not $Repository) { throw 'The repository must be specified.' }
$privateTagCommit = Get-GitHubTagCommit -Repository $Repository -Tag $selection.VersionTag -AllowMissing
$selection | Add-Member -NotePropertyName AutomationCommit -NotePropertyValue $commit
$selection | Add-Member -NotePropertyName PrivateTagCommitAtStart -NotePropertyValue $privateTagCommit
Write-MsiJson $selection $path
if ($env:GITHUB_OUTPUT) {
    @("version_tag=$($selection.VersionTag)", "commit=$commit", "private_tag_commit=$privateTagCommit") | Add-Content -LiteralPath $env:GITHUB_OUTPUT -Encoding utf8NoBOM
}
Write-Host "Selected $($selection.Bundle.URL)"
Write-Host "Official SHA256: $($selection.Bundle.SHA256)"
Write-Host "Official release commit: $($selection.Bundle.OfficialCommit)"
Write-Host "Automation commit: $commit"

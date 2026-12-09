# GitHub boolean inputs arrive as environment strings; keep validation out of shell interpolation.
[CmdletBinding()]
param(
    [string] $WinX64 = $env:BUILD_WIN_X64,
    [string] $WinX86 = $env:BUILD_WIN_X86,
    [string] $WinArm64 = $env:BUILD_WIN_ARM64
)
$ErrorActionPreference = 'Stop'
$selected = @()
foreach ($entry in @(@('x64', $WinX64), @('x86', $WinX86), @('arm64', $WinArm64))) {
    if ($entry[1] -notin 'true', 'false') { throw "Invalid architecture switch: $($entry[0])" }
    if ($entry[1] -eq 'true') { $selected += $entry[0] }
}
if (-not $selected.Count) { throw 'Select at least one Windows architecture.' }
$matrix = @{ architecture = $selected } | ConvertTo-Json -Compress
if ($env:GITHUB_OUTPUT) {
    @("matrix=$matrix", "architectures=$($selected -join ',')") | Add-Content -LiteralPath $env:GITHUB_OUTPUT -Encoding utf8NoBOM
}
Write-Host "Selected architectures: $($selected -join ', ')"

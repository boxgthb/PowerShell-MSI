# Source-build compatibility entry point for the shared direct WiX packager.
# Import in its own scope so standalone parameters cannot overwrite source-build parameters.
Import-Module (New-Module -Name DirectMsiBuilder -ScriptBlock {
    param($BuilderPath)
    . $BuilderPath
} -ArgumentList (Join-Path $PSScriptRoot 'Build-Msi.ps1')) -Force

function New-CommunityMsiPackage {
    param(
        [string] $RepositoryRoot,
        [string] $PayloadDirectory,
        [string] $Version,
        [string] $Framework,
        [string] $OutputDirectory,
        [ValidateSet('x64', 'x86', 'arm64')][string] $Architecture = 'x64'
    )
    $output = Get-MsiFileSystemPath $OutputDirectory
    $PayloadDirectory = Get-MsiFileSystemPath $PayloadDirectory
    $work = Join-Path $output ".work-$([guid]::NewGuid().ToString('N'))"
    $null = New-Item -ItemType Directory -Path $work -Force
    $cache = Join-Path ([IO.Path]::GetTempPath()) 'powershell-msi-cache'
    try {
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        New-DirectMsiPackage -PayloadDirectory $PayloadDirectory -Version $Version -Architecture $Architecture -OutputDirectory $output -CacheDirectory $cache -WorkDirectory $work
    } finally { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue }
}

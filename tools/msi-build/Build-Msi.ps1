# Copyright (c) Microsoft Corporation. Licensed under the MIT License.
# Standalone entry point: Windows PowerShell 5.1 or PowerShell 7, no repository/SDK required.
<#
.SYNOPSIS
Build community MSI packages from hash-verified official PowerShell MSIX bundles.
.EXAMPLE
.\Build-Msi.ps1
.EXAMPLE
.\Build-Msi.ps1 -Version 7.7.1 -Architecture x64,x86,arm64 -OutputDirectory .\msi
#>
[CmdletBinding()]
param(
    [string] $Version,
    [string] $BundleURL,
    [ValidateSet('x64', 'x86', 'arm64')][string[]] $Architecture = @('x64'),
    [string] $OutputDirectory = './artifacts',
    [string] $CacheDirectory = (Join-Path ([IO.Path]::GetTempPath()) 'powershell-msi-cache'),
    [string] $BundlePath,
    [string] $OfficialReleasePath
)

function Write-MsiJson {
    param($Value, [string] $Path)
    $json = ConvertTo-Json -InputObject $Value -Depth 15
    [IO.File]::WriteAllText($Path, $json + "`n", (New-Object Text.UTF8Encoding $false))
}

function Get-MsiFileSystemPath {
    param([string] $Path)
    $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
}

function Get-MsiFileHash {
    param([string] $Path)
    (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
}

function Get-MsiPayloadInventory {
    param([string] $Root)
    $prefix = [IO.Path]::GetFullPath($Root).TrimEnd('\', '/') + [IO.Path]::DirectorySeparatorChar
    @(Get-ChildItem -LiteralPath $Root -File -Recurse | ForEach-Object {
        [pscustomobject][ordered]@{
            Path = $_.FullName.Substring($prefix.Length).Replace('\', '/')
            Size = $_.Length
            SHA256 = Get-MsiFileHash $_.FullName
        }
    } | Sort-Object Path)
}

function Save-MsiArtifactChecksums {
    param([string] $Directory)
    $lines = @(Get-ChildItem -LiteralPath $Directory -File | Where-Object { $_.Extension -in '.msi', '.json' } | Sort-Object Name | ForEach-Object {
        "$(Get-MsiFileHash $_.FullName)  $($_.Name)"
    })
    [IO.File]::WriteAllLines((Join-Path $Directory 'SHA256SUMS'), [string[]] $lines, (New-Object Text.UTF8Encoding $false))
}

function Get-MsiGitHubJson {
    param([string] $Path)
    $headers = @{ Accept = 'application/vnd.github+json'; 'User-Agent' = 'PowerShell-MSI' }
    if ($env:GH_TOKEN) { $headers.Authorization = "Bearer $env:GH_TOKEN" }
    elseif ($env:GITHUB_TOKEN) { $headers.Authorization = "Bearer $env:GITHUB_TOKEN" }
    Invoke-RestMethod -Uri "https://api.github.com/$Path" -Headers $headers -UseBasicParsing
}

function Receive-MsiFile {
    param([string] $URL, [string] $Path, [string] $SHA256)
    if ((Test-Path -LiteralPath $Path -PathType Leaf) -and $SHA256 -and (Get-MsiFileHash $Path) -eq $SHA256) { return $Path }
    $null = New-Item -ItemType Directory -Path (Split-Path $Path -Parent) -Force
    $partial = "$Path.$([guid]::NewGuid().ToString('N')).download"
    try {
        for ($attempt = 1; $attempt -le 3; $attempt++) {
            try {
                Invoke-WebRequest -Uri $URL -OutFile $partial -UseBasicParsing
                if ($SHA256 -and (Get-MsiFileHash $partial) -ne $SHA256) { throw "SHA256 mismatch: $URL" }
                Move-Item -LiteralPath $partial -Destination $Path -Force
                return $Path
            } catch { if ($attempt -eq 3) { throw }; Write-Warning "Download attempt $attempt failed: $URL" }
        }
    } finally { Remove-Item -LiteralPath $partial -Force -ErrorAction SilentlyContinue }
}

function Get-OfficialMsixSelection {
    param([string] $Version, [string] $BundleURL, [string] $CacheDirectory)
    if ($BundleURL) {
        if ($BundleURL -cnotmatch '^https://github\.com/PowerShell/PowerShell/releases/download/v(\d+\.\d+\.\d+(?:-(?:preview|rc)\.\d+)?)/PowerShell-\1\.msixbundle$') {
            throw 'BundleURL must be a canonical official PowerShell .msixbundle release URL.'
        }
        $urlVersion = $Matches[1]
        if ($Version -and $Version.TrimStart('v') -ne $urlVersion) { throw 'Version and BundleURL disagree.' }
        $Version = $urlVersion
    }
    if ($Version) {
        $Version = $Version.TrimStart('v')
        if ($Version -notmatch '^\d+\.\d+\.\d+(?:-(?:preview|rc)\.\d+)?$') { throw 'Unsupported PowerShell version.' }
        $release = Get-MsiGitHubJson "repos/PowerShell/PowerShell/releases/tags/v$Version"
    } else { $release = Get-MsiGitHubJson 'repos/PowerShell/PowerShell/releases/latest'; $Version = $release.tag_name.TrimStart('v') }
    $tag = "v$Version"
    if ($release.tag_name -cne $tag -or $release.draft -or $Version -notmatch '^\d+\.\d+\.\d+(?:-(?:preview|rc)\.\d+)?$') { throw 'Invalid official release selection.' }
    $name = "PowerShell-$Version.msixbundle"
    $asset = @($release.assets | Where-Object name -CEQ $name)
    $manifest = @($release.assets | Where-Object name -CEQ 'hashes.sha256')
    if ($asset.Count -ne 1 -or $manifest.Count -ne 1) { throw "Release $tag must contain one $name and hashes.sha256." }
    $url = "https://github.com/PowerShell/PowerShell/releases/download/$tag/$name"
    if ($asset[0].browser_download_url -cne $url) { throw 'Unexpected official bundle origin.' }
    $manifestURL = "https://github.com/PowerShell/PowerShell/releases/download/$tag/hashes.sha256"
    if ($manifest[0].browser_download_url -cne $manifestURL) { throw 'Unexpected official checksum origin.' }
    $manifestDigest = ''
    if ($manifest[0].digest -match '^sha256:([a-fA-F0-9]{64})$') { $manifestDigest = $Matches[1].ToLowerInvariant() }
    $manifestPath = Receive-MsiFile $manifestURL (Join-Path $CacheDirectory "$tag-hashes.sha256") $manifestDigest
    $hashes = @(foreach ($line in Get-Content -LiteralPath $manifestPath) {
        if ($line -match '^([a-fA-F0-9]{64})\s+\*?(.+)$' -and $Matches[2] -ceq $name) { $Matches[1].ToLowerInvariant() }
    })
    if ($hashes.Count -ne 1) { throw 'The official checksum manifest must contain exactly one bundle entry.' }
    if ($asset[0].digest -and $asset[0].digest -cne "sha256:$($hashes[0])") { throw 'Official bundle digest and checksum manifest disagree.' }
    $object = (Get-MsiGitHubJson "repos/PowerShell/PowerShell/git/ref/tags/$tag").object
    for ($depth = 0; $object.type -eq 'tag' -and $depth -lt 8; $depth++) {
        $object = (Get-MsiGitHubJson "repos/PowerShell/PowerShell/git/tags/$($object.sha)").object
    }
    if ($object.type -ne 'commit' -or $object.sha -notmatch '^[0-9a-f]{40}$') { throw 'Official tag does not resolve to a commit.' }
    [pscustomobject][ordered]@{
        Version = $Version; VersionTag = $tag
        Bundle = [ordered]@{ Name = $name; URL = $url; SHA256 = $hashes[0]; Size = $asset[0].size; OfficialCommit = $object.sha
            HashManifestURL = $manifestURL; HashManifestSHA256 = Get-MsiFileHash $manifestPath; GitHubAssetDigest = $asset[0].digest }
    }
}

function Expand-MsiZip {
    param([string] $Path, [string] $Destination)
    $root = [IO.Path]::GetFullPath($Destination).TrimEnd('\', '/') + [IO.Path]::DirectorySeparatorChar
    $null = New-Item -ItemType Directory -Path $root -Force
    $seen = @{}
    $zip = [IO.Compression.ZipFile]::OpenRead($Path)
    try {
        foreach ($entry in $zip.Entries) {
            $name = $entry.FullName.Replace('\', '/')
            $target = [IO.Path]::GetFullPath((Join-Path $root $name))
            if (-not $target.StartsWith($root, [StringComparison]::OrdinalIgnoreCase) -or $name.Contains(':') -or $seen.ContainsKey($name)) { throw "Unsafe or duplicate archive path: $name" }
            $seen[$name] = $true
            if ($name.EndsWith('/')) { $null = New-Item -ItemType Directory -Path $target -Force; continue }
            $null = New-Item -ItemType Directory -Path (Split-Path $target -Parent) -Force
            [IO.Compression.ZipFileExtensions]::ExtractToFile($entry, $target, $false)
        }
    } finally { $zip.Dispose() }
}

function Initialize-MsiToolchain {
    param([string] $CacheDirectory, [string] $WorkDirectory)
    $commit = '16ac95d24d87c61a5d8300dae2d0619db06c555c'
    $hashes = [ordered]@{
        'assets/wix/Product.wxs' = '31a06ce582c2ac25c5806123106c43e63b19c620c9e6ba3a75840fd2616b72ba'
        'assets/wix/WixUIBannerBmp.png' = 'a5b52eb521eec60bac7c062a6da5c60a0e9bab62afae224426aa8e3449872ef9'
        'assets/wix/WixUIDialogBmp.png' = 'f7d15ada9d7dda4ce4dabb9f8865a5f2e054097008961e6beeb339e7c1426a67'
        'assets/wix/WixUIInfoIco.png' = '7a4ef56cb6c4bf90d0e31cf19c78ade6dcddd3e150d5c8b1fa125db345db49dd'
        'assets/Powershell_black.ico' = '541e130176053ea0e044a6a7a0fa49c70d287f5e81be2c0785471f1ac9586904'
        'assets/Powershell_av_colors.ico' = '6ccc0b5626975eb29ec75247a44bbbc194038a9ec37cca618ef6001549712cf0'
        'assets/Powershell_avatar.ico' = '2356d669e2166997f85bffdfe090278bc2b48f753f94dabd170b003f2fbce81a'
        'assets/ps_black_32x32.ico' = '7f2bd9c5992501a59560b9a25bd867374dcd10203bbedfdc8bf6042e85925a6d'
        'LICENSE.txt' = '7c77a44a8acd9b41fdc209864a8016b3d430b5d0e09309818d5b7444336df744'
    }
    foreach ($name in $hashes.Keys) {
        $cached = Receive-MsiFile "https://raw.githubusercontent.com/PowerShell/PowerShell/$commit/$name" (Join-Path $CacheDirectory "$commit/$name") $hashes[$name]
        $destination = Join-Path $WorkDirectory $name
        $null = New-Item -ItemType Directory -Path (Split-Path $destination -Parent) -Force
        Copy-Item -LiteralPath $cached -Destination $destination
    }
    $wixVersion = '3.14.1-8722.20240403.1'
    $wixHash = 'bb7221efe5cba420a2c2df260669aaf3f6a33a38681391ce5eeb23285509a2a0'
    $url = "https://pkgs.dev.azure.com/dnceng/public/_packaging/dotnet-eng/nuget/v3/flat2/microsoft.signed.wix/$wixVersion/microsoft.signed.wix.$wixVersion.nupkg"
    $archive = Receive-MsiFile $url (Join-Path $CacheDirectory 'wix.nupkg') $wixHash
    $wixRoot = Join-Path $WorkDirectory 'wix'
    Expand-MsiZip $archive $wixRoot
    $heat = @(Get-ChildItem -LiteralPath $wixRoot -File -Filter heat.exe -Recurse)
    if ($heat.Count -ne 1) { throw 'Expected one pinned WiX tool directory.' }
    foreach ($exe in 'heat.exe', 'candle.exe', 'light.exe', 'dark.exe') {
        if (-not (Test-Path -LiteralPath (Join-Path $heat[0].DirectoryName $exe) -PathType Leaf)) { throw "Missing pinned WiX tool: $exe" }
    }
    [pscustomobject]@{ Bin = $heat[0].DirectoryName; Version = $wixVersion; SHA256 = $wixHash; SourceCommit = $commit }
}

function Disable-MsiOnlineUpdate {
    param([string] $ProductWxsPath)
    $document = New-Object Xml.XmlDocument
    $document.PreserveWhitespace = $true
    $template = Get-Content -LiteralPath $ProductWxsPath -Raw
    $arm64Condition = '<?elseif $(sys.BUILDARCH) = "ARM64"?>'
    if (-not $template.Contains($arm64Condition)) { throw 'The pinned WiX template ARM64 architecture branch changed unexpectedly.' }
    $template = $template.Replace($arm64Condition, '<?elseif $(sys.BUILDARCH) = "arm64"?>')
    $document.LoadXml($template)
    $ns = New-Object Xml.XmlNamespaceManager($document.NameTable)
    $ns.AddNamespace('w', 'http://schemas.microsoft.com/wix/2006/wi')
    foreach ($selector in @(
        '//w:Property[@Id="PREVIOUS_USE_MU" or @Id="PREVIOUS_ENABLE_MU"]',
        '//w:SetProperty[@Id="USE_MU" or @Id="ENABLE_MU" or @Id="EnableMU"]',
        '//w:CustomAction[@Id="EnableMU"]', '//w:Custom[@Action="EnableMU"]',
        '//w:Component[@Id="MURegistryEntries"]', '//w:ComponentRef[@Id="MURegistryEntries"]',
        '//w:RegistryValue[@Name="UseMU" or @Name="EnableMU"]', '//w:Fragment[w:UI/w:Dialog[@Id="MuDialog"]]',
        '//w:DialogRef[@Id="MuDialog"]', '//w:Publish[@Dialog="MuDialog"]'
    )) {
        foreach ($node in @($document.SelectNodes($selector, $ns))) { [void] $node.ParentNode.RemoveChild($node) }
    }
    foreach ($node in @($document.SelectNodes('//w:Publish[@Value="MuDialog"]', $ns))) {
        if ($node.GetAttribute('Dialog') -eq 'ExplorerContextMenuDialog' -and $node.GetAttribute('Control') -eq 'Next') { $node.SetAttribute('Value', 'VerifyReadyDlg') }
        elseif ($node.GetAttribute('Dialog') -eq 'VerifyReadyDlg' -and $node.GetAttribute('Control') -eq 'Back') { $node.SetAttribute('Value', 'ExplorerContextMenuDialog') }
        else { throw 'Unexpected navigation to Microsoft Update dialog.' }
    }
    foreach ($node in @($document.SelectNodes('//comment()'))) {
        if ($node.Value -match 'Microsoft Update|\bMU\b|USE_MU|ENABLE_MU|MuDialog|EnableMU|UseMU') { [void] $node.ParentNode.RemoveChild($node) }
    }
    $document.SelectSingleNode('/w:Wix/w:Product', $ns).SetAttribute('Manufacturer', 'Community build from Microsoft PowerShell')
    $document.Save($ProductWxsPath)
    if ((Get-Content -LiteralPath $ProductWxsPath -Raw) -match 'USE_MU|ENABLE_MU|RegisterMicrosoftUpdate|MuDialog|EnableMU|UseMU|Microsoft Update') { throw 'Online update integration remains in WiX template.' }
}

function Invoke-MsiTool {
    param([string] $Path, [string[]] $Arguments, [string] $LogPath)
    $lines = & $Path @Arguments 2>&1
    $code = $LASTEXITCODE
    $lines | Out-File -LiteralPath $LogPath -Encoding utf8 -Append
    if ($code -ne 0) { throw "$(Split-Path $Path -Leaf) failed with exit code $code. See $LogPath`n$($lines -join "`n")" }
}

function Get-MsiRows {
    param($Database, [string] $Sql, [string[]] $Columns)
    $view = $Database.OpenView($Sql)
    try {
        # COM void methods emit null records in PowerShell unless their return values are suppressed.
        [void] $view.Execute()
        while ($record = $view.Fetch()) {
            try {
                $row = [ordered]@{}
                for ($i = 0; $i -lt $Columns.Count; $i++) { $row[$Columns[$i]] = [string] $record.StringData($i + 1) }
                [pscustomobject] $row
            } finally { [void] [Runtime.InteropServices.Marshal]::FinalReleaseComObject($record) }
        }
    } finally { [void] $view.Close(); [void] [Runtime.InteropServices.Marshal]::FinalReleaseComObject($view) }
}

function Test-MsiPackage {
    param([string] $Path, [string] $Architecture, [string] $ProductVersion, [array] $Inventory, [string] $WixBin, [string] $WorkDirectory, [string] $LogPath, [switch] $Preview)
    $installer = New-Object -ComObject WindowsInstaller.Installer
    $db = $installer.OpenDatabase($Path, 0)
    try {
        $summary = $db.SummaryInformation(0)
        try { $template = [string] $summary.Property(7) } finally { [void] [Runtime.InteropServices.Marshal]::FinalReleaseComObject($summary) }
        $properties = @{}
        foreach ($row in Get-MsiRows $db 'SELECT `Property`, `Value` FROM `Property`' @('Property', 'Value')) { $properties[$row.Property] = $row.Value }
        $platform = @{ x64 = 'x64'; x86 = 'Intel'; arm64 = 'Arm64' }[$Architecture]
        $upgrade = @{ x64 = '{31AB5147-9A97-4452-8443-D9709F0516E1}'; x86 = '{1D00683B-0F84-4DB8-A64F-2F98AD42FE06}'; arm64 = '{75C68AB2-09D8-46B8-B697-D829BDD4C94F}' }[$Architecture]
        if ($Preview) { $upgrade = @{ x64 = '{39243D76-ADAF-42B1-94FB-16ECF83237C8}'; x86 = '{86ABCFBD-1CCC-4A88-B8B2-0FACFDE29094}'; arm64 = '{F064CF16-97B7-4550-B392-CE0F4A6823A3}' }[$Architecture] }
        if ($template.Split(';')[0] -ine $platform -or $properties.ProductVersion -ne $ProductVersion -or $properties.UpgradeCode -ine $upgrade -or $properties.ProductCode -notmatch '^\{[a-fA-F0-9-]{36}\}$') { throw 'MSI architecture, ProductVersion, ProductCode or UpgradeCode mismatch.' }
        $directories = @{}; $components = @{}
        foreach ($row in Get-MsiRows $db 'SELECT `Directory`, `Directory_Parent`, `DefaultDir` FROM `Directory`' @('Directory', 'Directory_Parent', 'DefaultDir')) { $directories[$row.Directory] = $row }
        foreach ($row in Get-MsiRows $db 'SELECT `Component`, `Directory_` FROM `Component`' @('Component', 'Directory_')) { $components[$row.Component] = $row.Directory_ }
        $files = @(Get-MsiRows $db 'SELECT `File`, `Component_`, `FileName`, `FileSize` FROM `File`' @('File', 'Component_', 'FileName', 'FileSize'))
        if ($files.Count -ne $Inventory.Count) { throw 'MSI File table count differs from payload inventory.' }
        foreach ($table in @(@('CustomAction', 'Action', 'Target'), @('Property', 'Property', 'Value'), @('Registry', 'Name', 'Value'), @('Control', 'Dialog_', 'Text'))) {
            $sql = 'SELECT `' + $table[1] + '`, `' + $table[2] + '` FROM `' + $table[0] + '`'
            foreach ($row in Get-MsiRows $db $sql @('Name', 'Value')) {
                if ("$($row.Name) $($row.Value)" -match 'USE_MU|ENABLE_MU|RegisterMicrosoftUpdate|MuDialog|EnableMU|UseMU|Microsoft Update') { throw 'MSI still contains Microsoft Update integration.' }
            }
        }
    } finally {
        [void] [Runtime.InteropServices.Marshal]::FinalReleaseComObject($db)
        [void] [Runtime.InteropServices.Marshal]::FinalReleaseComObject($installer)
    }
    # dark extracts embedded cabinets without executing installer actions or installing PowerShell.
    $extract = Join-Path $WorkDirectory 'extracted-msi'
    $wxs = Join-Path $WorkDirectory 'extracted-msi.wxs'
    Invoke-MsiTool (Join-Path $WixBin 'dark.exe') @('-nologo', '-x', $extract, $Path, '-o', $wxs) $LogPath
    $xml = New-Object Xml.XmlDocument
    $xml.Load($wxs)
    $sources = @{}
    foreach ($node in $xml.SelectNodes('//*[local-name()="File"]')) { $sources[$node.GetAttribute('Id')] = $node.GetAttribute('Source') }
    $expected = @{}; $seen = @{}; $verified = @()
    foreach ($item in $Inventory) { $expected[$item.Path] = $item }
    foreach ($file in $files) {
        $parts = @($file.FileName.Split('|')[-1]); $dir = $components[$file.Component_]; $visited = @{}
        while ($dir -ne 'VersionFolder') {
            if (-not $dir -or -not $directories.ContainsKey($dir) -or $visited.ContainsKey($dir)) { throw 'Unexpected MSI directory tree.' }
            $visited[$dir] = $true
            $name = $directories[$dir].DefaultDir.Split(':')[0].Split('|')[-1]
            if ($name -ne '.') { $parts = @($name) + $parts }
            $dir = $directories[$dir].Directory_Parent
        }
        $relative = $parts -join '/'
        if (-not $expected.ContainsKey($relative) -or $seen.ContainsKey($relative) -or [long] $file.FileSize -ne $expected[$relative].Size) { throw "MSI File table path/size mismatch: $relative" }
        $seen[$relative] = $true
        if (-not $sources.ContainsKey($file.File)) { throw "Missing extracted MSI file: $relative" }
        $source = $sources[$file.File]
        if (-not [IO.Path]::IsPathRooted($source)) { $source = Join-Path $WorkDirectory $source }
        if (-not (Test-Path -LiteralPath $source -PathType Leaf) -or (Get-Item -LiteralPath $source).Length -ne $expected[$relative].Size -or (Get-MsiFileHash $source) -ne $expected[$relative].SHA256) { throw "MSI embedded file hash mismatch: $relative" }
        $verified += [pscustomobject]@{ Path = $relative; Size = $expected[$relative].Size; SHA256 = $expected[$relative].SHA256 }
    }
    [pscustomobject]@{
        Template = $template; ProductCode = $properties.ProductCode; ProductVersion = $properties.ProductVersion; UpgradeCode = $properties.UpgradeCode
        Files = @($verified | Sort-Object Path)
    }
}

function New-DirectMsiPackage {
    param([string] $PayloadDirectory, [string] $Version, [ValidateSet('x64', 'x86', 'arm64')][string] $Architecture = 'x64', [string] $OutputDirectory, [string] $CacheDirectory, [string] $WorkDirectory)
    $tools = Initialize-MsiToolchain $CacheDirectory $WorkDirectory
    $wxs = Join-Path $WorkDirectory 'assets/wix/Product.wxs'
    Disable-MsiOnlineUpdate $wxs
    $null = New-Item -ItemType Directory -Path (Join-Path $PayloadDirectory 'assets') -Force
    foreach ($icon in Get-ChildItem -LiteralPath (Join-Path $WorkDirectory 'assets') -Filter '*.ico' -File) {
        $target = Join-Path $PayloadDirectory "assets/$($icon.Name)"
        if (Test-Path -LiteralPath $target) {
            if ((Get-MsiFileHash $target) -ne (Get-MsiFileHash $icon.FullName)) { throw "Payload icon differs from pinned upstream icon: $($icon.Name)" }
        } else { Copy-Item -LiteralPath $icon.FullName -Destination $target }
    }
    $inventory = @(Get-MsiPayloadInventory $PayloadDirectory)
    if (-not $inventory.Count) { throw 'Cannot package an empty payload.' }
    $baseVersion = $Version.Split('-')[0]
    $revision = '0'
    if ($Version -match '-(?:preview|rc)\.(\d+)$') { $revision = $Matches[1] }
    $productVersion = "$baseVersion.$revision"
    $isPreview = if ($Version.Contains('-')) { 'True' } else { 'False' }
    $simpleVersion = $Version.Split('.')[0] + $(if ($isPreview -eq 'True') { '-preview' } else { '' })
    $programFiles = if ($Architecture -eq 'x86') { 'ProgramFilesFolder' } else { 'ProgramFiles64Folder' }
    $fileArchitecture = if ($Architecture -eq 'x64') { 'amd64' } else { $Architecture }
    $msi = Join-Path $OutputDirectory "PowerShell-$Version-win-$Architecture.msi"
    $log = Join-Path $OutputDirectory 'build.log'
    $msiPreviousTemp = $env:TEMP; $msiPreviousTmp = $env:TMP
    $env:TEMP = $WorkDirectory; $env:TMP = $WorkDirectory
    Push-Location $WorkDirectory
    try {
        Invoke-MsiTool (Join-Path $tools.Bin 'heat.exe') @('dir', $PayloadDirectory, '-nologo', '-gg', '-sfrag', '-srd', '-sreg', '-scom', '-dr', 'VersionFolder', '-cg', 'ApplicationFiles', '-var', 'var.PayloadDir', '-out', 'payload.wxs') $log
        Invoke-MsiTool (Join-Path $tools.Bin 'candle.exe') @('-nologo', '-arch', $Architecture, '-ext', 'WixUtilExtension', "-dPayloadDir=$PayloadDirectory", '-dProductName=PowerShell', "-dProductVersion=$productVersion", "-dProductSemanticVersion=$Version", "-dSimpleProductVersion=$simpleVersion", "-dIsPreview=$isPreview", "-dProductProgFilesDir=$programFiles", "-dFileArchitecture=$fileArchitecture", 'payload.wxs', $wxs) $log
        # The upstream per-machine HKMU shortcut triggers ICE57; ICE61 objects to AllowSameVersionUpgrades.
        # Retain upstream upgrade/shortcut behavior and keep every other MSI validation enabled.
        Invoke-MsiTool (Join-Path $tools.Bin 'light.exe') @('-nologo', '-spdb', '-sice:ICE57', '-sice:ICE61', '-ext', 'WixUIExtension', '-ext', 'WixUtilExtension', '-cultures:en-us', '-out', $msi, 'payload.wixobj', 'Product.wixobj') $log
        $metadata = Test-MsiPackage $msi $Architecture $productVersion $inventory $tools.Bin $WorkDirectory $log -Preview:($isPreview -eq 'True')
    } finally { Pop-Location; $env:TEMP = $msiPreviousTemp; $env:TMP = $msiPreviousTmp }
    $after = @(Get-MsiPayloadInventory $PayloadDirectory)
    if ((ConvertTo-Json -InputObject $inventory -Compress) -cne (ConvertTo-Json -InputObject $after -Compress)) { throw 'WiX modified the staged payload.' }
    Write-MsiJson $inventory (Join-Path $OutputDirectory 'payload-sha256.json')
    Write-MsiJson $metadata.Files (Join-Path $OutputDirectory 'msi-files-sha256.json')
    $bom = @($inventory | ForEach-Object { [ordered]@{ Pattern = [WildcardPattern]::Escape($_.Path); FileType = 'Product'; Architecture = @($Architecture) } })
    Write-MsiJson $bom (Join-Path $OutputDirectory 'windows-bom.json')
    $checks = [ordered]@{
        MsiFile = Split-Path $msi -Leaf; MsiSHA256 = Get-MsiFileHash $msi; Architecture = $Architecture
        MsiTemplate = $metadata.Template; MsiProductCode = $metadata.ProductCode; MsiProductVersion = $metadata.ProductVersion; MsiUpgradeCode = $metadata.UpgradeCode
        PayloadFiles = $inventory.Count; MsiFileCount = $metadata.Files.Count
        MsiMetadata = 'passed'; StagedPayload = 'passed'; MsiFileTable = 'passed'; MsiEmbeddedPayload = 'passed'; OnlineUpdateIntegration = 'absent'
    }
    Write-MsiJson $checks (Join-Path $OutputDirectory 'package-checks.json')
    [pscustomobject]@{ MsiFile = $checks.MsiFile; MsiSHA256 = $checks.MsiSHA256; MsiProductVersion = $productVersion; PayloadFiles = $inventory.Count
        OriginalMsiSourceCommit = $tools.SourceCommit; WixVersion = $tools.Version; WixArchiveSHA256 = $tools.SHA256 }
}

function Test-PowerShellPayloadIdentity {
    param([string] $Root, [string] $Version, [string] $Architecture)
    foreach ($name in 'pwsh.exe', 'pwsh.dll', 'System.Management.Automation.dll', 'pwrshplugin.dll', 'RegisterManifest.ps1') {
        if (-not (Test-Path -LiteralPath (Join-Path $Root $name) -PathType Leaf)) { throw "Missing official payload file: $name" }
    }
    $actual = [Diagnostics.FileVersionInfo]::GetVersionInfo((Join-Path $Root 'pwsh.dll')).FileVersion
    if ($actual -notmatch ('^' + [regex]::Escape($Version.Split('-')[0]) + '(?:\.|\s|$)')) { throw "Official binary version mismatch: $actual" }
    $stream = [IO.File]::OpenRead((Join-Path $Root 'pwsh.exe'))
    $reader = New-Object IO.BinaryReader $stream
    try {
        if ($reader.ReadUInt16() -ne 0x5a4d) { throw 'Invalid PowerShell PE header.' }
        $stream.Position = 0x3c; $offset = $reader.ReadInt32(); $stream.Position = $offset
        if ($reader.ReadUInt32() -ne 0x4550 -or $reader.ReadUInt16() -ne @{ x64 = 0x8664; x86 = 0x014c; arm64 = 0xaa64 }[$Architecture]) { throw 'PowerShell PE architecture mismatch.' }
    } finally { $reader.Dispose(); $stream.Dispose() }
}

function Test-OfficialMsixPayload {
    param([string] $Root, [string] $Version, [string] $Architecture)
    Test-PowerShellPayloadIdentity $Root $Version $Architecture
    $binaries = @(Get-ChildItem -LiteralPath $Root -File -Recurse | Where-Object { $_.Extension -in '.exe', '.dll' })
    $prefix = [IO.Path]::GetFullPath($Root).TrimEnd('\', '/') + [IO.Path]::DirectorySeparatorChar
    $signatureCheck = {
        $signature = Get-AuthenticodeSignature -LiteralPath $_.FullName
        $subject = ''; $thumbprint = ''
        if ($signature.SignerCertificate) { $subject = $signature.SignerCertificate.Subject; $thumbprint = $signature.SignerCertificate.Thumbprint }
        [pscustomobject]@{ Path = $_.FullName; Status = [string] $signature.Status; SignerSubject = [string] $subject; Thumbprint = [string] $thumbprint }
    }
    if ($PSVersionTable.PSVersion.Major -ge 7) { $signatures = @($binaries | ForEach-Object -Parallel $signatureCheck -ThrottleLimit 12) }
    else { $signatures = @($binaries | ForEach-Object $signatureCheck) }
    foreach ($item in $signatures) {
        $item.Path = $item.Path.Substring($prefix.Length).Replace('\', '/')
        if ($item.Status -ne 'Valid' -or $item.SignerSubject -notmatch '(?:^|,\s*)O=Microsoft Corporation(?:,|$)') { throw "Official binary signature failed: $($item.Path) ($($item.Status), $($item.SignerSubject))" }
    }
    if ($signatures.Count -ne $binaries.Count -or $binaries.Count -lt 4) { throw 'Incomplete official binary signature scan.' }
    Write-Host "Verified all $($signatures.Count) Microsoft-signed EXE/DLL files ($Architecture)."
    @($signatures | Sort-Object Path)
}

function Invoke-OfficialMsixBuild {
    param([string] $Version, [string] $BundleURL, [string[]] $Architecture, [string] $OutputDirectory, [string] $CacheDirectory, [string] $BundlePath, [string] $OfficialReleasePath)
    $ErrorActionPreference = 'Stop'
    if ([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT) { throw 'MSI packaging requires Windows.' }
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $CacheDirectory = Get-MsiFileSystemPath $CacheDirectory
    $OutputDirectory = Get-MsiFileSystemPath $OutputDirectory
    $null = New-Item -ItemType Directory -Path $CacheDirectory, $OutputDirectory -Force
    if ($OfficialReleasePath) {
        $selection = Get-Content -LiteralPath $OfficialReleasePath -Raw | ConvertFrom-Json
        if ($Version -or $BundleURL) { throw 'Do not combine resolved selection with Version/BundleURL.' }
    } else { $selection = Get-OfficialMsixSelection $Version $BundleURL $CacheDirectory }
    $Version = $selection.Version
    $bundle = $selection.Bundle
    if ($Version -notmatch '^\d+\.\d+\.\d+(?:-(?:preview|rc)\.\d+)?$' -or $selection.VersionTag -cne "v$Version" -or $bundle.URL -cne "https://github.com/PowerShell/PowerShell/releases/download/v$Version/PowerShell-$Version.msixbundle" -or $bundle.SHA256 -notmatch '^[0-9a-f]{64}$') { throw 'Invalid pinned official MSIX selection.' }
    if ($BundlePath) { $BundlePath = Get-MsiFileSystemPath $BundlePath; if (-not (Test-Path -LiteralPath $BundlePath -PathType Leaf)) { throw "MSIX bundle not found: $BundlePath" } }
    else { $BundlePath = Receive-MsiFile $bundle.URL (Join-Path $CacheDirectory $bundle.Name) $bundle.SHA256 }
    if ((Get-MsiFileHash $BundlePath) -cne $bundle.SHA256 -or (Get-Item -LiteralPath $BundlePath).Length -ne $bundle.Size) { throw 'Official MSIX bundle SHA256/size mismatch.' }
    if (-not $Architecture.Count -or @($Architecture | Where-Object { $_ -notin 'x64', 'x86', 'arm64' }).Count) { throw 'Select at least one supported architecture: x64, x86, arm64.' }
    foreach ($arch in @($Architecture | Select-Object -Unique)) {
        $output = Join-Path $OutputDirectory "win-$arch"
        $null = New-Item -ItemType Directory -Path $output -Force
        if (@(Get-ChildItem -LiteralPath $output -File | Where-Object { $_.Extension -in '.msi', '.json' -or $_.Name -eq 'SHA256SUMS' }).Count) { throw "Output already contains package records; use an empty output directory: $output" }
        $work = Join-Path $OutputDirectory ".work-$([guid]::NewGuid().ToString('N'))"
        $null = New-Item -ItemType Directory -Path $work
        try {
            $msixPath = Join-Path $work 'official.msix'
            $zip = [IO.Compression.ZipFile]::OpenRead($BundlePath)
            try {
                $entries = @($zip.Entries | Where-Object FullName -CEQ "PowerShell-$Version-win-$arch.msix")
                if ($entries.Count -ne 1) { throw "Official bundle does not contain exactly one $arch MSIX." }
                [IO.Compression.ZipFileExtensions]::ExtractToFile($entries[0], $msixPath, $false)
            } finally { $zip.Dispose() }
            $payload = Join-Path $work 'payload'
            Expand-MsiZip $msixPath $payload
            $manifest = New-Object Xml.XmlDocument
            $manifest.Load((Join-Path $payload 'AppxManifest.xml'))
            $identity = $manifest.SelectSingleNode('/*[local-name()="Package"]/*[local-name()="Identity"]')
            if (-not $identity -or $identity.GetAttribute('ProcessorArchitecture') -ine $arch -or -not $identity.GetAttribute('Publisher').Contains('O=Microsoft Corporation')) { throw 'Official MSIX manifest architecture/publisher mismatch.' }
            $excluded = @()
            foreach ($file in Get-ChildItem -LiteralPath $payload -File -Recurse) {
                $relative = $file.FullName.Substring($payload.Length + 1).Replace('\', '/')
                if ($relative -match '^(?:AppxManifest\.xml|AppxBlockMap\.xml|AppxSignature\.p7x|\[Content_Types\]\.xml|priconfig\.xml|[^/]+\.pri)$|^AppxMetadata/|^assets/.*\.png$') {
                    $excluded += [pscustomobject]@{ Path = $relative; SHA256 = Get-MsiFileHash $file.FullName }
                    Remove-Item -LiteralPath $file.FullName -Force
                }
            }
            $originals = @(Get-MsiPayloadInventory $payload)
            $signatures = @(Test-OfficialMsixPayload $payload $Version $arch)
            $package = New-DirectMsiPackage $payload $Version $arch $output $CacheDirectory $work
            $staged = @{}; foreach ($item in Get-MsiPayloadInventory $payload) { $staged[$item.Path] = $item.SHA256 }
            foreach ($item in $originals) { if ($staged[$item.Path] -cne $item.SHA256) { throw "Original MSIX file was changed: $($item.Path)" } }
            Write-MsiJson $selection (Join-Path $output 'official-msix.json')
            Write-MsiJson $originals (Join-Path $output 'official-files-sha256.json')
            Write-MsiJson $signatures (Join-Path $output 'official-signatures.json')
            Write-MsiJson $excluded (Join-Path $output 'msix-packaging-files.json')
            $automation = ''; $repo = ''; $buildUrl = ''
            if ($selection.PSObject.Properties.Name -contains 'AutomationCommit') { $automation = $selection.AutomationCommit }
            if ($env:GITHUB_REPOSITORY) { $repo = $env:GITHUB_REPOSITORY; $buildUrl = "https://github.com/$repo/actions/runs/$env:GITHUB_RUN_ID" }
            Write-MsiJson ([ordered]@{
                Version = $Version; Tag = "v$Version"; Architecture = $arch; PackagingMode = 'OfficialMSIX'
                AutomationCommit = $automation; SourceCommit = $automation; SourceRepository = $repo; BuildUrl = $buildUrl
                OfficialReleaseCommit = $bundle.OfficialCommit; OfficialBundleURL = $bundle.URL; OfficialBundleSHA256 = $bundle.SHA256
                OfficialMsixSHA256 = Get-MsiFileHash $msixPath; OriginalFilesPreserved = $true; OfficialPayloadFiles = $originals.Count; SignedBinaryFiles = $signatures.Count
                OnlineUpdateIntegration = $false; MicrosoftSignedInstaller = $false; Runtime = "win-$arch"
                OriginalMsiSourceCommit = $package.OriginalMsiSourceCommit; WixVersion = $package.WixVersion; WixArchiveSHA256 = $package.WixArchiveSHA256
                MsiFile = $package.MsiFile; MsiSHA256 = $package.MsiSHA256; MsiProductVersion = $package.MsiProductVersion; PayloadFiles = $package.PayloadFiles
                BuilderScriptSHA256 = Get-MsiFileHash $script:MsiBuilderPath
            }) (Join-Path $output 'provenance.json')
            Save-MsiArtifactChecksums $output
            Write-Host "Created $output/$($package.MsiFile); verified $($package.PayloadFiles) embedded MSI files."
        } finally { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

$script:MsiBuilderPath = $PSCommandPath
if ($MyInvocation.InvocationName -ne '.') {
    Invoke-OfficialMsixBuild -Version $Version -BundleURL $BundleURL -Architecture $Architecture -OutputDirectory $OutputDirectory -CacheDirectory $CacheDirectory -BundlePath $BundlePath -OfficialReleasePath $OfficialReleasePath
}

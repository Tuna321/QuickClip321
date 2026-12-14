[CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'Medium')]
param(
    [switch]$Uninstall,
    [string]$ArtifactDirectory = $PSScriptRoot,
    [string]$InstallRoot = (Join-Path $env:LOCALAPPDATA 'Programs\QuickClip321 V3'),
    [string]$StartMenuRoot = (Join-Path ([Environment]::GetFolderPath('Programs')) 'QuickClip321'),
    [string]$RegistryRoot = 'HKCU:\Software\Microsoft\Windows\CurrentVersion'
)

$ErrorActionPreference = 'Stop'
$exeName = 'QuickClip321.exe'
$runKey = Join-Path $RegistryRoot 'Run'
$runName = 'QuickClip321V3'
$uninstallKey = Join-Path $RegistryRoot 'Uninstall\QuickClip321V3'
$linkPath = Join-Path $StartMenuRoot 'QuickClip321.lnk'
$installExe = Join-Path $InstallRoot $exeName
$metadataPath = Join-Path $InstallRoot 'install.json'
$uninstallerPath = Join-Path $InstallRoot 'Uninstall-QuickClip321.ps1'

function Get-NormalizedPath([string]$Path) {
    [IO.Path]::GetFullPath($Path).TrimEnd('\')
}

function Test-ExactExecutableValue([string]$Value, [string]$ExpectedPath) {
    if ([string]::IsNullOrWhiteSpace($Value)) { return $false }
    $candidate = $Value.Trim()
    if ($candidate.StartsWith('"') -and $candidate.EndsWith('"')) {
        $candidate = $candidate.Substring(1, $candidate.Length - 2)
    }
    if (-not [IO.Path]::IsPathRooted($candidate)) { return $false }
    try { return [string]::Equals((Get-NormalizedPath $candidate), (Get-NormalizedPath $ExpectedPath), [StringComparison]::OrdinalIgnoreCase) }
    catch { return $false }
}

function Stop-IfRunning([string]$ExpectedPath) {
    $full = Get-NormalizedPath $ExpectedPath
    $running = Get-Process -Name 'QuickClip321' -ErrorAction SilentlyContinue | Where-Object {
        try { [string]::Equals((Get-NormalizedPath $_.Path), $full, [StringComparison]::OrdinalIgnoreCase) }
        catch { $false }
    }
    if ($running) { throw 'QuickClip321 is running. Exit it before installing or uninstalling.' }
}

function Remove-OwnedStartupValue {
    [CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'Medium')]
    param([string]$ExpectedPath)
    if (-not (Test-Path -LiteralPath $runKey)) { return }
    $properties = Get-ItemProperty -LiteralPath $runKey
    $property = $properties.PSObject.Properties[$runName]
    if ($null -ne $property -and (Test-ExactExecutableValue ([string]$property.Value) $ExpectedPath)) {
        if ($PSCmdlet.ShouldProcess("$runKey\$runName", 'Remove verified QuickClip321 startup entry')) {
            Remove-ItemProperty -LiteralPath $runKey -Name $runName
        }
    }
}

if ($Uninstall) {
    if (-not (Test-Path -LiteralPath $InstallRoot -PathType Container)) { throw "Install folder not found: $InstallRoot" }
    if (-not (Test-Path -LiteralPath $metadataPath -PathType Leaf)) { throw 'Install ownership metadata is missing. Refusing to remove files.' }
    $metadata = Get-Content -LiteralPath $metadataPath -Raw | ConvertFrom-Json
    if ($metadata.Product -ne 'QuickClip321' -or $metadata.InstallPath -ne (Get-NormalizedPath $installExe)) {
        throw 'Install ownership metadata does not match this location.'
    }
    Stop-IfRunning $installExe
    $entries = @(Get-ChildItem -LiteralPath $InstallRoot -Force)
    $allowed = @($exeName, 'install.json', 'Uninstall-QuickClip321.ps1')
    # Update transactions contain private rollback data. Leave them untouched.
    $unknown = @($entries | Where-Object { $allowed -notcontains $_.Name -and $_.Name -notmatch '^\.quickclip-update-[a-zA-Z0-9]+$' })
    if ($unknown.Count) { throw "Install folder contains user files. Preserved the folder. Unexpected entries: $($unknown.Name -join ', ')" }
    if (Test-Path -LiteralPath $installExe) {
        $actual = (Get-FileHash -LiteralPath $installExe -Algorithm SHA256).Hash.ToLowerInvariant()
        if ($actual -ne $metadata.Sha256) { throw 'Installed executable changed since installation. Preserved it and user data.' }
    }
    if (Test-Path -LiteralPath $uninstallKey) {
        $registered = Get-ItemProperty -LiteralPath $uninstallKey
        if ($registered.InstallLocation -and -not [string]::Equals((Get-NormalizedPath $registered.InstallLocation), (Get-NormalizedPath $InstallRoot), [StringComparison]::OrdinalIgnoreCase)) {
            throw 'Uninstall registration points to a different installation.'
        }
    }
    if (Test-Path -LiteralPath $linkPath) {
        $shell = New-Object -ComObject WScript.Shell
        $shortcut = $shell.CreateShortcut($linkPath)
        if (-not (Test-ExactExecutableValue $shortcut.TargetPath $installExe)) { throw "Start Menu shortcut belongs to another application: $linkPath" }
        if ($PSCmdlet.ShouldProcess($linkPath, 'Remove verified QuickClip321 shortcut')) { Remove-Item -LiteralPath $linkPath }
    }
    Remove-OwnedStartupValue $installExe
    if (Test-Path -LiteralPath $uninstallKey) {
        $registered = Get-ItemProperty -LiteralPath $uninstallKey
        if ($registered.InstallLocation -and [string]::Equals((Get-NormalizedPath $registered.InstallLocation), (Get-NormalizedPath $InstallRoot), [StringComparison]::OrdinalIgnoreCase)) {
            if ($PSCmdlet.ShouldProcess($uninstallKey, 'Remove verified uninstall registration')) { Remove-Item -LiteralPath $uninstallKey -Recurse }
        }
    }
    if ($PSCmdlet.ShouldProcess($InstallRoot, 'Remove verified application files only')) {
        Remove-Item -LiteralPath $installExe, $metadataPath, $uninstallerPath -Force -ErrorAction SilentlyContinue
        if (-not (Get-ChildItem -LiteralPath $InstallRoot -Force)) { Remove-Item -LiteralPath $InstallRoot }
    }
    Write-Output 'QuickClip321 was removed. Settings, history, and downloaded files were preserved.'
    return
}

$artifact = Join-Path $ArtifactDirectory 'QuickClip321-3.0.0-beta.9-win-x64.exe'
$hashFile = Join-Path $ArtifactDirectory 'SHA256-EXE.txt'
if (-not (Test-Path -LiteralPath $artifact -PathType Leaf)) { throw "Release executable not found: $artifact" }
if (-not (Test-Path -LiteralPath $hashFile -PathType Leaf)) { throw "SHA256-EXE.txt not found: $hashFile" }
$hashText = (Get-Content -LiteralPath $hashFile -Raw).Trim()
$hashMatch = [regex]::Match($hashText, '^(?:SHA256:\s*)?([0-9a-fA-F]{64})(?:\s+\*?.+)?$')
if (-not $hashMatch.Success) { throw 'SHA256-EXE.txt must contain a 64-character SHA-256, optionally followed by the artifact filename.' }
$expectedHash = $hashMatch.Groups[1].Value
$actualHash = (Get-FileHash -LiteralPath $artifact -Algorithm SHA256).Hash
if ($actualHash -ine $expectedHash) { throw 'Release executable SHA-256 verification failed.' }
if (Test-Path -LiteralPath $InstallRoot -PathType Container) {
    if (-not (Test-Path -LiteralPath $metadataPath -PathType Leaf)) { throw "Install folder already exists without QuickClip321 ownership metadata: $InstallRoot" }
    $old = Get-Content -LiteralPath $metadataPath -Raw | ConvertFrom-Json
    if ($old.Product -ne 'QuickClip321' -or $old.InstallPath -ne (Get-NormalizedPath $installExe)) { throw 'Existing install metadata does not match this application and path.' }
    $other = @(Get-ChildItem -LiteralPath $InstallRoot -Force | Where-Object { @($exeName, 'install.json', 'Uninstall-QuickClip321.ps1') -notcontains $_.Name -and $_.Name -notmatch '^\.quickclip-update-[a-zA-Z0-9]+$' })
    if ($other.Count) { throw 'Existing install folder contains unrecognized files. Nothing was changed.' }
}
Stop-IfRunning $installExe
if (Test-Path -LiteralPath $uninstallKey) {
    $registered = Get-ItemProperty -LiteralPath $uninstallKey
    if (!$registered.InstallLocation -or (Get-NormalizedPath $registered.InstallLocation) -ne (Get-NormalizedPath $InstallRoot)) {
        throw 'Uninstall entry belongs to another installation.'
    }
}
if (Test-Path -LiteralPath $linkPath) {
    $shell = New-Object -ComObject WScript.Shell
    $shortcut = $shell.CreateShortcut($linkPath)
    if (-not (Test-ExactExecutableValue $shortcut.TargetPath $installExe)) { throw "Start Menu shortcut already exists and points elsewhere: $linkPath" }
}
$installed = $false
if ($PSCmdlet.ShouldProcess($InstallRoot, 'Install verified QuickClip321 beta 9')) {
    New-Item -ItemType Directory -Force -Path $InstallRoot | Out-Null
    Copy-Item -LiteralPath $artifact -Destination $installExe -Force
    $installedHash = (Get-FileHash -LiteralPath $installExe -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($installedHash -ine $expectedHash) { throw 'Installed executable verification failed.' }
    $metadata = [ordered]@{ Product = 'QuickClip321'; Version = '3.0.0-beta.9'; Sha256 = $installedHash; InstallPath = (Get-NormalizedPath $installExe) }
    $metadata | ConvertTo-Json | Set-Content -LiteralPath $metadataPath -Encoding UTF8
    Copy-Item -LiteralPath $PSCommandPath -Destination $uninstallerPath -Force
    New-Item -ItemType Directory -Force -Path $StartMenuRoot | Out-Null
    $shell = New-Object -ComObject WScript.Shell
    $shortcut = $shell.CreateShortcut($linkPath)
    $shortcut.TargetPath = $installExe
    $shortcut.Arguments = '--show'
    $shortcut.WorkingDirectory = $InstallRoot
    $shortcut.Description = 'QuickClip321 media downloader'
    $shortcut.Save()
    New-Item -Path $uninstallKey -Force | Out-Null
    Set-ItemProperty -LiteralPath $uninstallKey -Name DisplayName -Value 'QuickClip321'
    Set-ItemProperty -LiteralPath $uninstallKey -Name DisplayVersion -Value '3.0.0-beta.9'
    Set-ItemProperty -LiteralPath $uninstallKey -Name Publisher -Value 'Tuna321'
    Set-ItemProperty -LiteralPath $uninstallKey -Name InstallLocation -Value $InstallRoot
    Set-ItemProperty -LiteralPath $uninstallKey -Name UninstallString -Value ('powershell.exe -NoProfile -ExecutionPolicy Bypass -File "{0}" -Uninstall -InstallRoot "{1}" -StartMenuRoot "{2}"' -f $uninstallerPath, $InstallRoot, $StartMenuRoot)
    New-ItemProperty -LiteralPath $uninstallKey -Name NoModify -Value 1 -PropertyType DWord -Force | Out-Null
    New-ItemProperty -LiteralPath $uninstallKey -Name NoRepair -Value 1 -PropertyType DWord -Force | Out-Null
    $installed = $true
}
if (-not $installed) { Write-Output 'No changes made.'; return }
Write-Output "Verified QuickClip321 3.0.0-beta.9 installed at $installExe. Start Menu shortcut created. App was not launched and startup was not enabled."

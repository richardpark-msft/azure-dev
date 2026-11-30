# Copyright (c) Microsoft Corporation. All rights reserved.
# Licensed under the MIT License.

<#
.SYNOPSIS
Tests a branch binary's machine-wide MSI self-update in a disposable Windows container.
.DESCRIPTION
Requires Docker in Windows-container mode. By default, the script selects the newest x64
release MSI older than the latest stable version and builds the current checkout using Git
and Go. Use OldVersion to select a different baseline, and optionally BranchBinary to supply
an existing x64 build reporting that version. The old release MSI establishes registration,
then the branch binary replaces its executable and runs the real update to latest stable.
Host installations are not changed. Logs and a JSON result are saved in OutputDirectory.
#>
[CmdletBinding()]
param(
    [ValidatePattern('^\d+\.\d+\.\d+$')]
    [string] $OldVersion,
    [string] $BranchBinary,
    [string] $Image = 'mcr.microsoft.com/windows/servercore:ltsc2022',
    [ValidateSet('process', 'hyperv')]
    [string] $Isolation = 'hyperv',
    [string] $OutputDirectory = (Join-Path (Get-Location).Path "msi-self-update-$([guid]::NewGuid())"),
    [switch] $InContainer
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 3

function Get-LatestStableVersion {
    $latest = ([string](Invoke-RestMethod 'https://aka.ms/azure-dev/versions/cli/latest' -TimeoutSec 30)).Trim()
    if ($latest -notmatch '^\d+\.\d+\.\d+$') {
        throw "Unexpected latest stable version: $latest."
    }
    return $latest
}

function Get-ReleaseMsiUrl {
    param([string] $Version)
    return "https://azuresdkartifacts.z5.web.core.windows.net/azd/standalone/release/$Version/azd-windows-amd64.msi"
}

function Find-BaselineVersion {
    param([version] $Latest)
    $tags = & git --no-pager ls-remote --tags --refs https://github.com/Azure/azure-dev.git 'refs/tags/azure-dev-cli_*'
    if ($LASTEXITCODE -ne 0) {
        throw 'Could not list upstream azd release tags. Supply -OldVersion to choose the baseline explicitly.'
    }
    $candidates = foreach ($tag in $tags) {
        if ($tag -match '\trefs/tags/azure-dev-cli_(\d+\.\d+\.\d+)$' -and [version]$Matches[1] -lt $Latest) {
            $Matches[1]
        }
    }
    foreach ($candidate in ($candidates | Sort-Object { [version]$_ } -Descending)) {
        # A release tag can exist before its MSI is published.
        try {
            $null = Invoke-WebRequest -UseBasicParsing -Method Head -Uri (Get-ReleaseMsiUrl $candidate) -TimeoutSec 30
            return $candidate
        } catch {
            if (-not $_.Exception.PSObject.Properties['Response'] -or
                $null -eq $_.Exception.Response -or [int]$_.Exception.Response.StatusCode -ne 404) {
                throw
            }
        }
    }
    throw "No published x64 MSI was found older than stable azd $Latest. Supply -OldVersion to choose a baseline."
}

function Build-BranchBinary {
    param([string] $SourceDirectory, [string] $Version, [string] $Destination)
    Push-Location -LiteralPath $SourceDirectory
    $oldGOOS, $oldGOARCH = $env:GOOS, $env:GOARCH
    try {
        $commit = & git --no-pager rev-parse HEAD
        if ($LASTEXITCODE -ne 0) {
            throw 'Could not determine the checkout commit.'
        }
        $env:GOOS = 'windows'
        $env:GOARCH = 'amd64'
        $ldflags = "-X 'github.com/azure/azure-dev/cli/azd/internal.Version=$Version (commit $commit)'"
        & go build -o $Destination -ldflags $ldflags
        if ($LASTEXITCODE -ne 0) {
            throw 'Could not build the x64 branch binary.'
        }
    } finally {
        $env:GOOS = $oldGOOS
        $env:GOARCH = $oldGOARCH
        Pop-Location
    }
}

if (-not $InContainer) {
    if ($PSBoundParameters.ContainsKey('BranchBinary')) {
        if (-not $BranchBinary -or -not (Test-Path -LiteralPath $BranchBinary -PathType Leaf)) {
            throw 'Supply -BranchBinary with the path to your x64 branch azd.exe.'
        }
        if (-not $OldVersion) {
            throw 'Supply -OldVersion to match the version reported by -BranchBinary.'
        }
    }
    if (-not (Get-Command docker -ErrorAction SilentlyContinue)) {
        throw 'Docker must be available and running a Windows-container daemon.'
    }
    $dockerOS = & docker info --format '{{.OSType}}'
    if ($LASTEXITCODE -ne 0 -or $dockerOS -ne 'windows') {
        throw 'Docker must be available and running a Windows-container daemon.'
    }
    if (Test-Path -LiteralPath $OutputDirectory) {
        throw 'Use a new OutputDirectory so previous test results are not overwritten.'
    }
    if (-not $OldVersion) {
        $OldVersion = Find-BaselineVersion (Get-LatestStableVersion)
    }

    $results = New-Item -ItemType Directory -Path $OutputDirectory
    Write-Host "Results: $($results.FullName)"
    Write-Host "Baseline MSI: $OldVersion"
    $containerBinary = Join-Path $results.FullName 'branch.exe'
    if ($BranchBinary) {
        Copy-Item -LiteralPath $BranchBinary -Destination $containerBinary
    } else {
        $sourceDirectory = Join-Path $PSScriptRoot '..\..\cli\azd'
        Build-BranchBinary $sourceDirectory $OldVersion $containerBinary
    }
    Copy-Item -LiteralPath $PSCommandPath -Destination (Join-Path $results.FullName 'test.ps1')
    & docker run --rm --isolation $Isolation --user ContainerAdministrator `
        --env AZD_MSI_TEST_CONTAINER=1 `
        --mount "type=bind,source=$($results.FullName),target=C:\results" `
        $Image powershell.exe -NoProfile -ExecutionPolicy Bypass `
        -File C:\results\test.ps1 -InContainer -OldVersion $OldVersion
    if ($LASTEXITCODE -ne 0) {
        throw "MSI self-update test failed. Inspect the logs in $($results.FullName)."
    }
    return
}

# The MSI must never run on the host through an accidental direct invocation.
if ($env:AZD_MSI_TEST_CONTAINER -ne '1' -or $PSCommandPath -ne 'C:\results\test.ps1') {
    throw 'The container worker must be launched by this script through Docker.'
}
if (-not $OldVersion) {
    throw 'The container worker requires -OldVersion.'
}
if ($env:PROCESSOR_ARCHITECTURE -ne 'AMD64') {
    throw 'This test requires an x64 Windows container and an x64 branch binary.'
}

function Assert-Test {
    param([bool] $Condition, [string] $Message)
    if (-not $Condition) {
        throw $Message
    }
}

function Get-AzdVersion {
    param([string] $Executable)
    $json = & $Executable version --output json
    Assert-Test ($LASTEXITCODE -eq 0) "Could not run version on $Executable."
    return (($json -join "`n") | ConvertFrom-Json).azd.version
}

$env:AZD_CONFIG_DIR = 'C:\azd-test-config'
$env:AZURE_DEV_COLLECT_TELEMETRY = 'no'
$env:AZD_SKIP_UPDATE_CHECK = 'true'
$env:AZD_FORCE_TTY = 'false'
$env:NO_COLOR = '1'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$installDir = "C:\Program Files\O'Connor & Tools\azd"
$exe = Join-Path $installDir 'azd.exe'
$result = [ordered]@{ passed = $false; oldVersion = $OldVersion; installDir = $installDir }
try {
    $latest = Get-LatestStableVersion
    Assert-Test ([version]$OldVersion -lt [version]$latest) 'OldVersion must be older than the latest stable release.'
    $result.targetVersion = $latest

    # Give the branch code release metadata so the production-only update command can run.
    $branchVersion = Get-AzdVersion 'C:\results\branch.exe'
    Assert-Test ($branchVersion -eq $OldVersion) "Branch binary version must be $OldVersion, not $branchVersion."

    $msi = 'C:\results\old.msi'
    $url = Get-ReleaseMsiUrl $OldVersion
    Invoke-WebRequest -UseBasicParsing -Uri $url -OutFile $msi
    Assert-Test ((Get-AuthenticodeSignature -LiteralPath $msi).Status -eq 'Valid') 'Old MSI signature is not valid.'
    $initial = Start-Process -FilePath "$env:SystemRoot\System32\msiexec.exe" -PassThru -ArgumentList @(
        '/i', "`"$msi`"", '/qn', '/norestart', '/L*v', '"C:\results\initial-install.log"',
        'ALLUSERS=1', "INSTALLDIR=`"$installDir`"", 'MSIRESTARTMANAGERCONTROL=DisableShutdown'
    )
    if (-not $initial.WaitForExit(300000)) {
        $initial.Kill()
        $initial.WaitForExit()
        throw 'Initial MSI exceeded five minutes. The container will be discarded.'
    }
    $initial.WaitForExit()
    Assert-Test ($initial.ExitCode -eq 0) "Initial MSI returned $($initial.ExitCode). Inspect initial-install.log."
    Assert-Test ((Get-AzdVersion $exe) -eq $OldVersion) 'The baseline MSI did not install the expected version.'
    $oldProducts = @(Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*' |
        Where-Object { $_.PSObject.Properties['DisplayName'] -and $_.DisplayName -eq 'Azure Developer CLI' })
    Assert-Test ($oldProducts.Count -eq 1) 'Expected one registered baseline MSI product.'

    # Keep the real MSI registration, but exercise this branch's updater rather than release code.
    Copy-Item -LiteralPath 'C:\results\branch.exe' -Destination $exe -Force
    Assert-Test ((Get-Content -LiteralPath (Join-Path $installDir '.installed-by.txt') -Raw).Trim() -eq 'msi') `
        'The installed executable is not marked as MSI-installed.'
    $beforeHash = (Get-FileHash -LiteralPath $exe -Algorithm SHA256).Hash
    $update = Start-Process -FilePath $exe -PassThru -ArgumentList @(
        'update', '--channel', 'stable', '--no-prompt', '--debug'
    ) -RedirectStandardOutput 'C:\results\update.stdout.log' -RedirectStandardError 'C:\results\update.stderr.log'
    if (-not $update.WaitForExit(300000)) {
        $update.Kill()
        $update.WaitForExit()
        throw 'Self-update exceeded five minutes. The container will be discarded.'
    }
    $update.WaitForExit()
    Assert-Test ($update.ExitCode -eq 0) "Self-update returned $($update.ExitCode). Inspect update logs."
    $updateOutput = Get-Content -LiteralPath 'C:\results\update.stdout.log' -Raw
    Assert-Test ($updateOutput -notmatch 'Restart Windows to complete the update') `
        'MSI requested a Windows restart. Reboot completion needs a VM test.'

    $afterVersion = Get-AzdVersion $exe
    Assert-Test ($afterVersion -eq $latest) "Expected $latest after update, got $afterVersion."
    Assert-Test ((Get-FileHash -LiteralPath $exe -Algorithm SHA256).Hash -ne $beforeHash) 'Executable was not replaced.'
    Assert-Test ((Get-AuthenticodeSignature -LiteralPath $exe).Status -eq 'Valid') 'Updated executable signature is not valid.'
    $registeredDir = (Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Azure Dev CLI').InstallDir
    Assert-Test ($registeredDir.TrimEnd('\') -eq $installDir) 'MSI registration lost the custom installation directory.'
    $machinePath = [Environment]::GetEnvironmentVariable('PATH', 'Machine')
    Assert-Test (@($machinePath.Split(';') | Where-Object { $_.TrimEnd('\') -eq $installDir }).Count -eq 1) `
        'Machine PATH must contain the installation directory exactly once.'

    $products = @(Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*' |
        Where-Object { $_.PSObject.Properties['DisplayName'] -and $_.DisplayName -eq 'Azure Developer CLI' })
    Assert-Test ($products.Count -eq 1) 'Expected exactly one MSI product after upgrade.'
    Assert-Test ($products[0].PSChildName -ne $oldProducts[0].PSChildName) 'Old MSI product registration was not replaced.'
    $version = [version]$latest
    $msiVersion = '{0}.{1}.{2}' -f $version.Major, $version.Minor, (($version.Build + 1) * 100)
    Assert-Test ($products[0].DisplayVersion -eq $msiVersion) "Expected registered MSI version $msiVersion."

    # Cleanup runs after the old process exits because its renamed image is still locked until then.
    $deadline = (Get-Date).AddSeconds(30)
    do {
        $leftovers = @(Get-ChildItem -LiteralPath $installDir -Force |
            Where-Object { $_.Name -like 'azd-update-backup*' -or $_.Name -like 'azd-update-msi-*' -or
                $_.Name -like '.azd-update-*' })
        if ($leftovers.Count -eq 0) { break }
        Start-Sleep -Milliseconds 250
    } while ((Get-Date) -lt $deadline)
    $leftoverNames = @($leftovers | ForEach-Object { $_.Name }) -join ', '
    Assert-Test ($leftovers.Count -eq 0) "Update files were not cleaned up: $leftoverNames."
    $result.installedVersion = $afterVersion
    $result.passed = $true
    Write-Host "PASS: branch updater installed $latest with registration, PATH, and cleanup intact."
} catch {
    $result.error = $_.Exception.Message
    throw
} finally {
    $result | ConvertTo-Json | Set-Content -LiteralPath 'C:\results\result.json' -Encoding UTF8
    if (Test-Path -LiteralPath $installDir) {
        Get-ChildItem -LiteralPath $installDir -Filter 'install.log' -Recurse | ForEach-Object {
            Copy-Item -LiteralPath $_.FullName -Destination "C:\results\$($_.Directory.Name)-install.log"
        }
    }
}

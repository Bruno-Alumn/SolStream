# Sets SolStream's virtual display up, switches it off as Device Manager does,
# and checks that Set up turns it back on -- and leaves alone one that is not
# recorded as SolStream's; then removes it. While it is there, it is moved about
# the desktop under a stream, which needs what tests/stream/stream_test.py does.
#
#     ./display_test.ps1 -Setup path\to\SolStreamSetup-X.Y.Z.exe
#
# Run elevated, on a machine kept for tests: it installs a display driver.
param([Parameter(Mandatory)][string]$Setup)
$ErrorActionPreference = 'Stop'

$log = Join-Path $env:ProgramData 'SolStream\solstream-install.log'
$state = 'HKLM:\SOFTWARE\SolStream'

function Invoke-Setup([string[]]$Arguments, [int]$Expected = 0) {
    $process = Start-Process $Setup -ArgumentList $Arguments -PassThru
    # Asked for now, or the exit code is lost once it has ended.
    $null = $process.Handle
    if (-not $process.WaitForExit(240000)) { throw "$Arguments did not end" }
    if ($process.ExitCode -ne $Expected) { throw "$Arguments ended with $($process.ExitCode)" }
}

function Assert-That([bool]$Holds, [string]$What) {
    if (-not $Holds) { throw "not so: $What" }
    Write-Host "  ok: $What"
}

function Get-Display {
    @(Get-PnpDevice -Class Display -PresentOnly |
        Where-Object { $_.HardwareID -contains 'Root\MttVDD' })
}

if (Get-Display) { throw 'the driver is here already; not touching it' }

# The publisher trusted beforehand, as nobody is here to answer when Windows
# asks. From the very package SolStream fetches, whose hash it checks.
$agent = Join-Path $PSScriptRoot '..\..\windows\SolStreamAgent'
$source = (Get-Content "$agent\driver_install.h" -Raw) + (Get-Content "$agent\driver_install.cpp" -Raw)
$version = [regex]::Match($source, 'kDriverVersion\[\]\s*=\s*"([^"]+)"').Groups[1].Value
$hash = [regex]::Match($source, 'kPackageSha256\[\]\s*=\s*"([0-9a-f]{64})"').Groups[1].Value
$folder = Join-Path ([IO.Path]::GetTempPath()) "display-test-$([guid]::NewGuid().ToString('N'))"
$null = New-Item -ItemType Directory $folder
$zip = Join-Path $folder 'driver.zip'
Invoke-WebRequest "https://github.com/VirtualDrivers/Virtual-Display-Driver/releases/download/$version/VirtualDisplayDriver-x86.Driver.Only.zip" -OutFile $zip
if ((Get-FileHash $zip).Hash -ne $hash) { throw 'the driver package is not the one SolStream uses' }
Expand-Archive $zip $folder
$signer = (Get-AuthenticodeSignature (Get-ChildItem $folder -Recurse -Filter 'mttvdd.cat')).SignerCertificate
$store = [Security.Cryptography.X509Certificates.X509Store]::new('TrustedPublisher', 'LocalMachine')
$store.Open('ReadWrite')
$store.Add($signer)

try {
    Write-Host 'Set up'
    Invoke-Setup '--install-display-driver'
    $display = Get-Display
    Assert-That ($display.Count -eq 1 -and $display[0].Status -eq 'OK') 'the display runs'
    $id = $display[0].InstanceId
    Assert-That ((Get-ItemProperty $state).DisplayDriverDevice -eq $id) 'and is recorded as SolStream''s'

    Write-Host 'Moved about the desktop while it is streamed'
    python (Join-Path $PSScriptRoot '..\stream\moved_display_test.py') --host-exe $Setup
    Assert-That ($LASTEXITCODE -eq 0) 'the stream goes along'

    Write-Host 'Switched off, and set up again'
    Disable-PnpDevice -InstanceId $id -Confirm:$false
    Assert-That ((Get-PnpDevice -InstanceId $id).Status -ne 'OK') 'it is off'
    Invoke-Setup '--install-display-driver'
    $display = Get-Display
    Assert-That ($display.Count -eq 1 -and $display[0].InstanceId -eq $id) 'it is the same one'
    Assert-That ($display[0].Status -eq 'OK') 'and it runs again'

    Write-Host 'Switched off, and not SolStream''s'
    Disable-PnpDevice -InstanceId $id -Confirm:$false
    Set-ItemProperty $state DisplayDriverDevice ''
    try {
        Invoke-Setup '--install-display-driver' 1
        Assert-That ((Get-PnpDevice -InstanceId $id).Status -ne 'OK') 'it is left off'
    } finally {
        Set-ItemProperty $state DisplayDriverDevice $id
    }

    Write-Host 'Removed'
    Invoke-Setup '--uninstall', '--now'
    Assert-That (-not (Get-Display)) 'the display is gone'
} catch {
    if (Test-Path $log) { Get-Content $log -Tail 60 }
    throw
} finally {
    $store.Remove($signer)
    $store.Close()
}

# Installs SolStream, sets it up another way, installs it again, and checks that
# what was changed stays so; then removes it, and that installing afterwards
# gives everything back.
#
#     ./setup_test.ps1 -Setup path\to\SolStreamSetup-X.Y.Z.exe
#
# Run elevated, on a machine kept for tests: it really installs and removes.
param([Parameter(Mandatory)][string]$Setup)
$ErrorActionPreference = 'Stop'

$task = 'SolStream Host'
$folder = Join-Path $env:ProgramFiles 'SolStream'
$desktop = Join-Path ([Environment]::GetFolderPath('CommonDesktopDirectory')) 'SolStream.lnk'
$menu = Join-Path ([Environment]::GetFolderPath('CommonPrograms')) 'SolStream.lnk'

function Invoke-Setup([string[]]$Arguments) {
    $process = Start-Process $Setup -ArgumentList $Arguments -PassThru
    # Asked for now, or the exit code is lost once it has ended.
    $null = $process.Handle
    if (-not $process.WaitForExit(120000)) { throw "$Arguments did not end" }
    if ($process.ExitCode -ne 0) { throw "$Arguments ended with $($process.ExitCode)" }
}

function Assert-That([bool]$Holds, [string]$What) {
    if (-not $Holds) { throw "not so: $What" }
    Write-Host "  ok: $What"
}

# Whether Windows would start it at logon: the task on, and a trigger that is.
function Test-StartsAtLogon {
    $found = Get-ScheduledTask -TaskName $task
    $found.Settings.Enabled -and @($found.Triggers | Where-Object { $_ -and $_.Enabled }).Count -gt 0
}

if (Test-Path $folder) { throw "SolStream is installed here already; not touching it" }
try {
    Write-Host 'A first install'
    Invoke-Setup '--install'
    Assert-That (Test-Path "$folder\SolStream.exe") 'it is installed'
    Assert-That ((Test-Path $desktop) -and (Test-Path $menu)) 'with both shortcuts'
    Assert-That (Test-StartsAtLogon) 'and starts at logon'

    Write-Host 'Again, with a shortcut deleted and the task disabled'
    Remove-Item $desktop
    $null = Disable-ScheduledTask -TaskName $task
    Invoke-Setup '--install'
    Assert-That (-not (Test-Path $desktop)) 'the deleted shortcut stays away'
    Assert-That (Test-Path $menu) 'the other one stays'
    Assert-That (-not (Test-StartsAtLogon)) 'and it still does not start at logon'

    Write-Host 'Removed, with a file left behind, and installed again'
    Invoke-Setup '--uninstall', '--now'
    Assert-That (-not (Test-Path $menu)) 'its shortcut is gone'
    $null = New-Item -ItemType Directory -Force $folder
    Set-Content (Join-Path $folder 'SolStream.exe') 'left behind'
    Invoke-Setup '--install'
    Assert-That ((Test-Path $desktop) -and (Test-Path $menu)) 'both shortcuts are back'
    Assert-That (Test-StartsAtLogon) 'and it starts at logon'
} finally {
    Invoke-Setup '--uninstall', '--now'
}

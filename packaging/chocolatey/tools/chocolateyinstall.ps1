$ErrorActionPreference = 'Stop'

# SolStream updates itself, and Chocolatey, which reviews each version before it
# offers it, is not told: its next upgrade could be to an older one than is
# there, and would end the stream to put it in. --force installs it all the same.
$installed = (Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\SolStream' `
  -ErrorAction SilentlyContinue).DisplayVersion -as [version]
if ($installed -and $installed -gt ($env:ChocolateyPackageVersion -as [version]) -and -not $env:ChocolateyForce) {
  Write-Host "SolStream $installed is already installed, newer than this package; leaving it."
  return
}

# The setup is SolStream itself: --install does the install without a window,
# and Chocolatey runs it elevated, so there is no UAC prompt either.
$pp = Get-PackageParameters
$arguments = @('--install')
# The virtual display only when asked for: installing the driver makes Windows
# ask whether to trust its publisher, which an unattended install can't answer.
if ($pp['DisplayDriver']) { $arguments += '--with-display-driver' }
if ($pp['NoDesktopShortcut']) { $arguments += '--no-desktop-shortcut' }
if ($pp['NoStartMenu']) { $arguments += '--no-start-menu' }
if ($pp['NoLogon']) { $arguments += '--no-logon' }
# Over a SolStream already there, what isn't named stays as it is. Naming any of
# the three says all three, which is how one is turned back on.
if ($pp['NoDesktopShortcut'] -or $pp['NoStartMenu'] -or $pp['NoLogon']) { $arguments += '--options-chosen' }

$packageArgs = @{
  packageName    = $env:ChocolateyPackageName
  fileType       = 'exe'
  url64bit       = 'https://github.com/Bruno-Alumn/SolStream/releases/download/v2.10.0/SolStreamSetup-2.10.0.exe'
  checksum64     = 'dac1cc77b6105a6e35115b858f0e3b3b8653a2f54b909c317a15a9b03b4eccc4'
  checksumType64 = 'sha256'
  silentArgs     = $arguments -join ' '
  validExitCodes = @(0)
}
Install-ChocolateyPackage @packageArgs

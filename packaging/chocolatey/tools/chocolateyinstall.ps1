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

$packageArgs = @{
  packageName    = $env:ChocolateyPackageName
  fileType       = 'exe'
  url64bit       = 'https://github.com/Bruno-Alumn/SolStream/releases/download/v2.2.2/SolStreamSetup-2.2.2.exe'
  checksum64     = 'daaddbed3866015ee1cdaeb7cd06fc59176fac4e049c1ae9b47e5537a5ec4332'
  checksumType64 = 'sha256'
  silentArgs     = $arguments -join ' '
  validExitCodes = @(0)
}
Install-ChocolateyPackage @packageArgs

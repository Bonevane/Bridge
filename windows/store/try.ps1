# Installs the Store package on this (build) machine and uses it: does it start
# from the Start menu's entry, keep an existing pairing, open at login, show a
# notification, run its tools, and leave nothing behind? Only for build
# machines: it trusts a throwaway certificate and removes Bridge again.
param([Parameter(Mandatory)] $Package, [Parameter(Mandatory)] $Shots)
$ErrorActionPreference = "Stop"
if (-not $env:CI) { throw "only for a build machine" }
$id = Get-Content "$PSScriptRoot/identity.json" -Raw | ConvertFrom-Json
New-Item $Shots -ItemType Directory -Force | Out-Null
Add-Type -AssemblyName System.Windows.Forms, System.Drawing, System.Security
Add-Type @'
using System; using System.Runtime.InteropServices;
public struct Pt { public int x, y; }
public static class U {
  [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern IntPtr FindWindow(string c, string t);
  [DllImport("user32.dll")] public static extern bool ClientToScreen(IntPtr w, ref Pt p);
  [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr w);
  [DllImport("user32.dll")] public static extern bool SetCursorPos(int x, int y);
  [DllImport("user32.dll")] public static extern void mouse_event(uint f, int x, int y, uint d, IntPtr e);
}
'@
function Shoot($name) {
  $b = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds
  $s = New-Object System.Drawing.Bitmap $b.Width, $b.Height
  [System.Drawing.Graphics]::FromImage($s).CopyFromScreen($b.Location, [System.Drawing.Point]::Empty, $b.Size)
  $s.Save("$Shots\store-$name.png")
}
$failed = @()
function Check($what, $ok) { Write-Host "$(if ($ok) { 'ok  ' } else { 'FAIL' }) $what"; if (-not $ok) { $script:failed += $what } }

# A pairing and settings as Bridge from the zip leaves them. "counted" keeps
# this machine out of the install count.
$old = "$env:APPDATA\Bridge"; New-Item $old -ItemType Directory -Force | Out-Null
$plain = [Text.Encoding]::UTF8.GetBytes("endpointtest`n" + ("ab" * 32))
[IO.File]::WriteAllBytes("$old\credentials", [Security.Cryptography.ProtectedData]::Protect($plain, $null, "CurrentUser"))
Set-Content "$old\counted" ""
Set-Content "$old\settings.json" "{`n  `"launch_at_login`": true,`n  `"max_size`": 1600`n}"
Remove-Item "$old\Bridge.log" -ErrorAction SilentlyContinue

# The Store signs packages; here a certificate that lives as long as the machine.
$cert = New-SelfSignedCertificate -Type Custom -Subject $id.publisher -KeyUsage DigitalSignature -CertStoreLocation Cert:\CurrentUser\My `
  -TextExtension "2.5.29.37={text}1.3.6.1.5.5.7.3.3", "2.5.29.19={text}"
$signed = Join-Path $env:RUNNER_TEMP "try.msix"; Copy-Item $Package $signed
Export-Certificate -Cert $cert -FilePath "$env:RUNNER_TEMP\try.cer" | Out-Null
Import-Certificate "$env:RUNNER_TEMP\try.cer" -CertStoreLocation Cert:\LocalMachine\TrustedPeople | Out-Null
$signtool = (Get-ChildItem "${env:ProgramFiles(x86)}\Windows Kits\10\bin\10.*\x64\signtool.exe" | Select-Object -Last 1).FullName
& $signtool sign /fd SHA256 /sha1 $cert.Thumbprint $signed | Out-Host
if ($LASTEXITCODE) { throw "signing failed" }
Add-AppxPackage $signed
$app = Get-AppxPackage $id.name
Check "installed ($($app.PackageFullName))" $app
$data = "$env:LOCALAPPDATA\Packages\$($app.PackageFamilyName)\LocalState\Bridge"
$state = "HKCU:\Software\Classes\Local Settings\Software\Microsoft\Windows\CurrentVersion\AppModel\SystemAppData\$($app.PackageFamilyName)\BridgeAtLogin"

# As from the Start menu.
explorer.exe "shell:AppsFolder\$($app.PackageFamilyName)!Bridge"
Start-Sleep 10; Shoot "launched"
$log = Get-Content "$data\Bridge.log" -Raw -ErrorAction SilentlyContinue
Check "it knows it's from the Store" ($log -match "from the Microsoft Store")
Check "it kept the pairing" (Test-Path "$data\credentials")
Check "nothing went to the old folder" (-not (Test-Path "$old\Bridge.log"))
$window = [U]::FindWindow([NullString]::Value, "Bridge Settings")
Check "Settings opened" ($window -ne [IntPtr]::Zero)

# Click "Open at login", the first switch, on and off again.
function Click-Switch {
  [U]::SetForegroundWindow($window) | Out-Null; Start-Sleep -m 500
  $p = New-Object Pt; $p.x = 450; $p.y = 87; [U]::ClientToScreen($window, [ref]$p) | Out-Null
  [U]::SetCursorPos($p.x, $p.y) | Out-Null; Start-Sleep -m 300
  [U]::mouse_event(2, 0, 0, 0, 0); Start-Sleep -m 60; [U]::mouse_event(4, 0, 0, 0, 0); Start-Sleep 3
  (Get-ItemProperty $state -ErrorAction SilentlyContinue).State
}
$on = Click-Switch; Shoot "login-on"
Check "Windows opens it at login (state $on)" ($on -eq 2)
$off = Click-Switch; Shoot "login-off"
Check "and doesn't any more (state $off)" ($off -ne 2)
Check "still running" (Get-Process Bridge -ErrorAction SilentlyContinue)
Get-Process Bridge -ErrorAction SilentlyContinue | Stop-Process; Start-Sleep 2

# Bridge's own notification, and its tools, from inside the package.
$inside = @{ PackageFamilyName = $app.PackageFamilyName; AppId = "Bridge"; PreventBreakaway = $true }
Invoke-CommandInDesktopPackage @inside -Command "$($app.InstallLocation)\Bridge.exe" -Args "--tray --after-update"
Start-Sleep 6; Shoot "notification"
foreach ($tool in "adb version", "dumbpipe --version") {
  $exe, $arg = $tool.Split(" ")
  $out = "$env:RUNNER_TEMP\$exe.txt"
  Invoke-CommandInDesktopPackage @inside -Command "cmd.exe" -Args "/c `"`"$($app.InstallLocation)\$exe.exe`" $arg > `"$out`" 2>&1`""
  Start-Sleep 3
  $said = Get-Content $out -Raw -ErrorAction SilentlyContinue
  Check "$tool`: $("$said".Split("`n")[0].Trim())" ($said -match "\d+\.\d+")
}
$log = Get-Content "$data\Bridge.log" -Raw
Check "no notification failed" ($log -notmatch "toast failed")
Write-Host "--- Bridge.log"; Write-Host $log
Get-Process Bridge -ErrorAction SilentlyContinue | Stop-Process; Start-Sleep 2

Remove-AppxPackage $app.PackageFullName
Check "uninstalling leaves nothing behind" (-not (Test-Path $data))
if ($failed) { throw "failed: $($failed -join '; ')" }

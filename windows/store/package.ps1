# Puts a built Bridge into a Microsoft Store package (.msix).
#
#   store/package.ps1 -Files <folder with Bridge.exe and the rest> -Out Bridge.msix
#
# The Store signs it, so what comes out here isn't signed and won't install by
# itself. identity.json holds what Partner Center calls Bridge.
param([Parameter(Mandatory)] $Files, [Parameter(Mandatory)] $Out)
$ErrorActionPreference = "Stop"
$here = $PSScriptRoot
$id = Get-Content "$here/identity.json" -Raw | ConvertFrom-Json

# The Store wants four numbers, doesn't take a 0 in front and keeps the last
# one for itself: Bridge 0.4.1 is 1.4.1.0 there, and 1.0.0 will be 2.0.0.0.
$v = ([regex]'(?m)^version = "(\d+)\.(\d+)\.(\d+)"').Match((Get-Content "$here/../Cargo.toml" -Raw)).Groups
if (-not $v[1].Success) { throw "no version in Cargo.toml" }
$version = "$([int]$v[1].Value + 1).$($v[2].Value).$($v[3].Value).0"

$layout = Join-Path ([IO.Path]::GetTempPath()) "bridge-package"
if (Test-Path $layout) { Remove-Item $layout -Recurse }
New-Item "$layout/Assets" -ItemType Directory | Out-Null
Copy-Item "$Files/*" $layout
Copy-Item "$here/../assets/store/*.png" "$layout/Assets"

$manifest = Get-Content "$here/AppxManifest.xml" -Raw
$words = @{ NAME = $id.name; PUBLISHER = $id.publisher; PUBLISHER_NAME = $id.publisherName; TITLE = $id.title; VERSION = $version }
foreach ($w in $words.Keys) { $manifest = $manifest.Replace("@$w@", [Security.SecurityElement]::Escape($words[$w])) }
[IO.File]::WriteAllText("$layout/AppxManifest.xml", $manifest)

# makeappx and makepri come with the Windows SDK; take the newest.
$sdk = Get-ChildItem "${env:ProgramFiles(x86)}\Windows Kits\10\bin\10.*\x64\makeappx.exe" | Sort-Object { [version]$_.Directory.Parent.Name } | Select-Object -Last 1
$bin = $sdk.DirectoryName
function Run($exe) { & "$bin\$exe" @args | Out-Host; if ($LASTEXITCODE) { throw "$exe failed" } }

# The index that lets Windows pick the right size of each picture.
$config = Join-Path ([IO.Path]::GetTempPath()) "bridge-pri.xml"
Run makepri.exe createconfig /cf $config /dq en-US /o
# By itself it would put the large pictures in a separate package.
[xml]$c = Get-Content $config
$c.resources.packaging | ForEach-Object { [void]$_.ParentNode.RemoveChild($_) }
$c.Save($config)
Run makepri.exe new /pr $layout /cf $config /mn "$layout/AppxManifest.xml" /of "$layout/resources.pri" /o
Run makeappx.exe pack /d $layout /p $Out /o
Write-Host "Bridge $version for the Store: $Out"

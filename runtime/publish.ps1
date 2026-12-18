<#
  Publica dist\CreadorPeliculasRuntime-<versión>.zip en la carpeta de Google Drive.

  Uso:
    powershell -NoProfile -ExecutionPolicy Bypass -File publish.ps1 [-Version X.Y.Z]

  Lee release.json (en el repo: subcarpeta de Drive relativa a la raíz y cuántas
  versiones conservar) y release.local.json (ignorado por git, uno por equipo:
  drive_root = carpeta de Google Drive para escritorio). Copia vía .part, verifica
  el SHA-256 de lo copiado, escribe <zip>.sha256 («<hash>  <archivo>», como los
  demás juegos de la carpeta) y borra las versiones viejas de este paquete más
  allá de keep_versions. Si falta release.local.json o drive_root, no hace nada.
  build.ps1 lo llama al final; también sirve para publicar un ZIP ya armado.
#>
param([string]$Version)

$ErrorActionPreference = 'Stop'
$here = $PSScriptRoot
$repo = Split-Path -Parent $here
if (-not $Version) { $Version = (Get-Content (Join-Path $here 'VERSION') -TotalCount 1).Trim() }
function Step([string]$t) { Write-Host "==> $t" -ForegroundColor Cyan }
# Sin Get-FileHash: no siempre está disponible en Windows PowerShell.
function Get-Sha256([string]$Path) {
    $alg = [Security.Cryptography.SHA256]::Create(); $fs = [IO.File]::OpenRead($Path)
    try { -join ($alg.ComputeHash($fs) | ForEach-Object { $_.ToString('x2') }) } finally { $fs.Dispose(); $alg.Dispose() }
}

$cfg = Get-Content (Join-Path $repo 'release.json') -Raw -Encoding UTF8 | ConvertFrom-Json
$drive = $cfg.targets.drive
if (-not $drive -or -not $drive.enabled) { Write-Host 'Drive deshabilitado en release.json; no se publica.'; return }
$localPath = Join-Path $repo 'release.local.json'
if (-not (Test-Path $localPath)) { Write-Host 'Falta release.local.json (drive_root de este equipo); no se publica en Drive.' -ForegroundColor Yellow; return }
$local = Get-Content $localPath -Raw -Encoding UTF8 | ConvertFrom-Json
if (-not $local.drive_root) { Write-Host 'release.local.json no tiene drive_root; no se publica en Drive.' -ForegroundColor Yellow; return }
if (-not (Test-Path $local.drive_root -PathType Container)) { throw "No existe la carpeta de Google Drive: $($local.drive_root)" }

$game = $cfg.game
$name = "$game-$Version.zip"
$zip = Join-Path $here "dist\$name"
if (-not (Test-Path $zip)) { throw "No existe $zip. Ejecutá build.ps1 primero." }
$dest = Join-Path $local.drive_root ($drive.subfolder.Replace('/', '\'))

Step "Publicando en Google Drive: $dest"
New-Item -ItemType Directory -Force -Path $dest | Out-Null
$hash = Get-Sha256 $zip
$part = Join-Path $dest "$name.part"
Copy-Item $zip $part -Force
$copied = Get-Sha256 $part
if ($copied -ne $hash) { Remove-Item $part -Force; throw "El SHA-256 de la copia en Drive no coincide ($copied <> $hash)." }
Move-Item $part (Join-Path $dest $name) -Force
[IO.File]::WriteAllText((Join-Path $dest "$name.sha256"), "$hash  $name", [Text.UTF8Encoding]::new($false))
Write-Host "   $name  $hash"

# Versiones viejas: solo archivos de este paquete (<game>-X.Y.Z.zip[.sha256]).
$keep = if ($drive.keep_versions) { [int]$drive.keep_versions } else { 1 }
$pattern = '^' + [regex]::Escape($game) + '-(\d+(?:\.\d+)+)\.zip(?:\.sha256)?$'
$versions = @(Get-ChildItem $dest -File | ForEach-Object { if ($_.Name -match $pattern) { $Matches[1] } } | Sort-Object -Unique { [version]$_ } -Descending)
foreach ($old in ($versions | Select-Object -Skip $keep)) {
    foreach ($f in "$game-$old.zip", "$game-$old.zip.sha256") {
        $p = Join-Path $dest $f
        if (Test-Path $p) { Remove-Item $p -Force; Write-Host "   Borrado (versión vieja): $f" }
    }
}
Step "Listo: $(Join-Path $dest $name)"

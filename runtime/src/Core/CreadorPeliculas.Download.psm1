# CreadorPeliculas.Download.psm1 — descarga del disco (.iso) desde Internet Archive.
# Compatible con Windows PowerShell 5.1. Refleja linux/creador/download.py: mismas reglas
# (data\download.json) y misma verificación (tamaño y SHA-1 de games.json, los que publica archive.org).
#
#   Se descarga a <carpeta>\<archivo>.part y se reanuda con Range si la conexión se corta
#   (hasta `retries` intentos seguidos sin avanzar). Solo cuando el tamaño y el SHA-1 coinciden
#   se renombra al nombre del catálogo (iso.file); si no coinciden, se borra.
#   En archive.org el archivo puede llamarse distinto (iso.downloadFile: allí es MS3DMM01E01.iso).

Set-StrictMode -Version 2.0

$script:SrcRoot = Split-Path -Parent $PSScriptRoot
$script:Settings = $null
$script:DefaultTransport = { param($Url, $Offset, $Timeout) Open-CpHttpStream -Url $Url -Offset $Offset -Timeout $Timeout }

function Get-CpDownloadSettings {
    if (-not $script:Settings) { $script:Settings = [IO.File]::ReadAllText((Join-Path $script:SrcRoot 'data\download.json'), [Text.Encoding]::UTF8) | ConvertFrom-Json }
    $script:Settings
}

function Get-CpIsoDownloadName {
    <# Nombre del disco en Internet Archive (iso.downloadFile o, si no está, iso.file). #>
    param([Parameter(Mandatory)][string]$Id)
    $iso = (Get-CpGame $Id).iso
    $name = $null
    if ($iso -is [Collections.IDictionary]) { $name = $iso['downloadFile'] } elseif ($iso.PSObject.Properties['downloadFile']) { $name = $iso.downloadFile }
    $(if ($name) { [string]$name } else { [string]$iso.file })
}

function Get-CpIsoDownloadUrl {
    param([Parameter(Mandatory)][string]$Id)
    $s = Get-CpDownloadSettings
    $base = $(if ($env:CP3D_DOWNLOAD_URL) { $env:CP3D_DOWNLOAD_URL } else { $s.baseUrl })
    if (-not $base.EndsWith('/')) { $base += '/' }
    $base + [Uri]::EscapeDataString((Get-CpIsoDownloadName $Id))
}

function Get-CpDownloadFolder {
    param([Parameter(Mandatory)][string]$Root)
    Join-Path $Root (Get-CpDownloadSettings).folder
}

function Get-CpDownloadBytes {
    <# Total a descargar para los juegos indicados (todos si no se indica ninguno). #>
    param([string[]]$GameIds)
    if (-not $GameIds) { $GameIds = @(Get-CpCatalog | ForEach-Object { $_.id }) }
    $total = 0L
    foreach ($id in $GameIds) { $total += [long](Get-CpGame $id).iso.size }
    $total
}

function Format-CpDownloadStatus {
    <#
      Texto de progreso: «Descargando el disco: 120 MB de 331 MB — 2,4 MB/s — faltan unos 2 min».
      $BytesPerSecond es $null mientras todavía no hay una medición (se muestra «calculando el tiempo…»).
      Mismo formato que download.status_text en Linux.
    #>
    param([long]$Have, [long]$Size, $BytesPerSecond)
    $text = "Descargando el disco: $(Format-CpSize $Have) de $(Format-CpSize $Size)"
    if ($null -eq $BytesPerSecond) { return "$text — calculando el tiempo…" }
    $bps = [double]$BytesPerSecond
    $inv = [Globalization.CultureInfo]::InvariantCulture
    $speed = $(if ($bps -ge 1MB) { [string]::Format($inv, '{0:0.0} MB/s', $bps / 1MB).Replace('.', ',') } else { [string]::Format($inv, '{0:0} KB/s', [Math]::Max(1, $bps / 1KB)) })
    if ($bps -lt 1) { return "$text — $speed" }
    $left = [Math]::Ceiling(($Size - $Have) / $bps)
    $eta = $(if ($left -lt 60) { 'faltan menos de 1 min' }
        elseif ($left -lt 3600) { "faltan unos $([Math]::Ceiling($left / 60)) min" }
        else { $m = [Math]::Ceiling($left / 60); "faltan unas $([Math]::Floor($m / 60)) h $('{0:00}' -f ($m % 60)) min" })
    "$text — $speed — $eta"
}

function Open-CpHttpStream {
    <#
      Transporte real (TLS 1.2, sigue redirecciones). Devuelve @{ Status; Stream; Close }.
      Con $Offset > 0 pide el resto del archivo (206); un servidor sin Range responde 200 con todo.
    #>
    param([string]$Url, [long]$Offset = 0, [int]$Timeout = 30)
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    $req = [Net.HttpWebRequest][Net.WebRequest]::Create($Url)
    $req.UserAgent = 'CreadorPeliculasRuntime'
    $req.AllowAutoRedirect = $true
    $req.Timeout = $Timeout * 1000
    $req.ReadWriteTimeout = $Timeout * 1000
    if ($Offset -gt 0) { $req.AddRange($Offset) }
    try { $resp = [Net.HttpWebResponse]$req.GetResponse() }
    catch [Net.WebException] {
        if ($_.Exception.Response) {
            $st = [int]([Net.HttpWebResponse]$_.Exception.Response).StatusCode
            $_.Exception.Response.Close()
            return @{ Status = $st; Stream = $null; Close = {} }
        }
        throw
    }
    $stream = $resp.GetResponseStream()
    @{ Status = [int]$resp.StatusCode; Stream = $stream; Close = { $stream.Dispose(); $resp.Close() }.GetNewClosure() }
}

function Get-CpFileSha1 {
    param([Parameter(Mandatory)][string]$Path)
    $sha = [Security.Cryptography.SHA1]::Create()
    $fs = [IO.File]::OpenRead($Path)
    try { ([BitConverter]::ToString($sha.ComputeHash($fs)) -replace '-', '').ToLowerInvariant() }
    finally { $fs.Dispose(); $sha.Dispose() }
}

function Test-CpIsoFile {
    <# $true si el archivo tiene el tamaño y el SHA-1 del disco del juego. #>
    param([Parameter(Mandatory)][string]$Id, [Parameter(Mandatory)][string]$Path)
    $g = Get-CpGame $Id
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $false }
    if ((Get-Item -LiteralPath $Path).Length -ne [long]$g.iso.size) { return $false }
    (Get-CpFileSha1 $Path) -eq ([string]$g.iso.sha1).ToLowerInvariant()
}

function Save-CpIsoDownload {
    <#
      Descarga el disco del juego $Id a $Folder y devuelve su ruta. Si ya está descargado y verificado,
      no lo vuelve a bajar. $OnProgress recibe (porcentaje, texto); $Cancel es el hashtable de
      Start-CpBackground (con .Cancel = $true se detiene y se borra lo descargado a medias).
    #>
    param([Parameter(Mandatory)][string]$Id, [Parameter(Mandatory)][string]$Folder, [scriptblock]$OnProgress, $Cancel,
        [scriptblock]$Transport = $script:DefaultTransport, [int]$RetryDelay = 2)
    $s = Get-CpDownloadSettings
    $g = Get-CpGame $Id
    $size = [long]$g.iso.size
    $target = Join-Path $Folder $g.iso.file
    $part = "$target.part"
    $url = Get-CpIsoDownloadUrl $Id
    $progress = { param($p, $m) if ($OnProgress) { & $OnProgress $p $m } }
    $cancelled = { $Cancel -and $Cancel.Cancel }

    New-Item -ItemType Directory -Force -Path $Folder | Out-Null
    if (Test-CpIsoFile -Id $Id -Path $target) { & $progress 100 "$($g.name): disco ya descargado."; return $target }

    Write-CpLog Info "Descargando $Id desde $url"
    $failures = 0
    $buffer = New-Object byte[] 262144
    # Velocidad: bytes recibidos en los últimos 5 s (muestras de cada actualización de la barra).
    $samples = New-Object 'Collections.Generic.Queue[object]'
    try {
        while ($true) {
            $have = $(if (Test-Path -LiteralPath $part) { (Get-Item -LiteralPath $part).Length } else { 0L })
            if ($have -gt $size) { Remove-Item -LiteralPath $part -Force; $have = 0L }
            if ($have -eq $size) { break }
            if (& $cancelled) { throw (New-Object OperationCanceledException) }
            $before = $have
            try {
                $r = & $Transport $url $have ([int]$s.timeoutSeconds)
                $samples.Clear()   # tras un corte o una espera, se vuelve a medir
                try {
                    if ($r.Status -eq 200) { $have = 0L }
                    elseif ($r.Status -ne 206) { throw (New-Object Net.WebException("el servidor respondió HTTP $($r.Status)")) }
                    $mode = $(if ($have -gt 0) { [IO.FileMode]::Append } else { [IO.FileMode]::Create })
                    $out = New-Object IO.FileStream($part, $mode, [IO.FileAccess]::Write)
                    try {
                        $last = [DateTime]::MinValue
                        while (($n = $r.Stream.Read($buffer, 0, $buffer.Length)) -gt 0) {
                            if (& $cancelled) { throw (New-Object OperationCanceledException) }
                            $out.Write($buffer, 0, $n); $have += $n
                            if ($have -gt $size) { throw (New-CpError '3DM-DSC-002' @{ game = $g.name; reason = 'es más grande que el original' }) }
                            $now = [DateTime]::UtcNow
                            if (($now - $last).TotalMilliseconds -ge 250) {
                                $last = $now
                                $samples.Enqueue(@($now, $have))
                                while ($samples.Count -gt 1 -and ($now - $samples.Peek()[0]).TotalSeconds -gt 5) { [void]$samples.Dequeue() }
                                $first = $samples.Peek(); $dt = ($now - $first[0]).TotalSeconds
                                $bps = $(if ($dt -ge 1) { ($have - $first[1]) / $dt } else { $null })
                                & $progress ([int](97 * $have / $size)) (Format-CpDownloadStatus -Have $have -Size $size -BytesPerSecond $bps)
                            }
                        }
                    } finally { $out.Dispose() }
                } finally { & $r.Close }
            } catch {
                if ($_.Exception -is [OperationCanceledException]) { throw }
                if ($_.Exception -is [CreadorException]) { Remove-Item -LiteralPath $part -Force -ErrorAction SilentlyContinue; throw }
                $e = $_.Exception; while ($e.InnerException) { $e = $e.InnerException }
                $failures++
                Write-CpLog Warn "Descarga de $Id interrumpida (intento $failures): $($e.Message)"
                if ($failures -ge [int]$s.retries) { throw (New-CpError '3DM-DSC-001' @{ game = $g.name; detail = $e.Message } $_.Exception) }
                & $progress ([int](97 * $have / $size)) 'Se cortó la descarga del disco. Reintentando…'
                Start-Sleep -Seconds ([Math]::Min(10, $RetryDelay * $failures))
                continue
            }
            if ($have -gt $before) { $failures = 0 }
            elseif (++$failures -ge [int]$s.retries) { throw (New-CpError '3DM-DSC-001' @{ game = $g.name; detail = 'el servidor no envió datos' }) }
        }
        & $progress 98 'Verificando el disco descargado…'
        $sha = Get-CpFileSha1 $part
        if ($sha -ne ([string]$g.iso.sha1).ToLowerInvariant()) {
            Remove-Item -LiteralPath $part -Force -ErrorAction SilentlyContinue
            throw (New-CpError '3DM-DSC-002' @{ game = $g.name; reason = 'la suma de verificación no coincide' })
        }
        Move-Item -LiteralPath $part -Destination $target -Force
        Write-CpLog Info "Disco de $Id descargado y verificado: $target"
        & $progress 100 'Disco descargado y verificado.'
        $target
    } catch {
        if ($_.Exception -is [OperationCanceledException]) { Remove-Item -LiteralPath $part -Force -ErrorAction SilentlyContinue }
        throw
    }
}

function Remove-CpDownloadedIso {
    <# Borra un disco descargado (y su carpeta si queda vacía). Solo toca archivos dentro de la carpeta de descargas. #>
    param([Parameter(Mandatory)][string]$Root, [Parameter(Mandatory)][string]$Path)
    $folder = Get-CpDownloadFolder $Root
    if (-not (Test-CpSamePath (Split-Path -Parent $Path) $folder)) { return }
    Remove-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
    if ((Test-Path -LiteralPath $folder) -and -not (Get-ChildItem -LiteralPath $folder -Force | Select-Object -First 1)) {
        Remove-Item -LiteralPath $folder -Force -ErrorAction SilentlyContinue
    }
}

Export-ModuleMember -Function Get-CpDownloadSettings, Get-CpIsoDownloadName, Get-CpIsoDownloadUrl, Get-CpDownloadFolder, Get-CpDownloadBytes, Format-CpDownloadStatus, Open-CpHttpStream,
    Get-CpFileSha1, Test-CpIsoFile, Save-CpIsoDownload, Remove-CpDownloadedIso

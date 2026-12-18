# download.py — descarga del disco (.iso) desde Internet Archive.
# Refleja src/Core/CreadorPeliculas.Download.psm1: mismas reglas (src/data/download.json) y misma
# verificación (tamaño y SHA-1 de games.json, los que publica archive.org).
#
#   Se descarga a <carpeta>/<archivo>.part y se reanuda con Range si la conexión se corta
#   (hasta `retries` intentos seguidos sin avanzar). Solo cuando el tamaño y el SHA-1 coinciden
#   se renombra al nombre del catálogo (iso.file); si no coinciden, se borra.
#   En archive.org el archivo puede llamarse distinto (iso.downloadFile: allí es MS3DMM01E01.iso).

import collections
import hashlib
import math
import json
import os
import socket
import time
import urllib.error
import urllib.parse
import urllib.request

from . import core
from .errors import CpError, Cancelled, log

USER_AGENT = 'CreadorPeliculasRuntime'
_settings = None


def settings():
    global _settings
    if _settings is None:
        with open(os.path.join(core.DATA_DIR, 'download.json'), encoding='utf-8-sig') as f:
            _settings = json.load(f)
    return _settings


def download_name(gid):
    """Nombre del disco en Internet Archive (iso.downloadFile o, si no está, iso.file)."""
    iso = core.game(gid)['iso']
    return iso.get('downloadFile') or iso['file']


def iso_url(gid):
    base = os.environ.get('CP3D_DOWNLOAD_URL') or settings()['baseUrl']
    if not base.endswith('/'):
        base += '/'
    return base + urllib.parse.quote(download_name(gid), safe='')


def download_folder(root):
    return os.path.join(root, settings()['folder'])


def total_bytes(game_ids=None):
    ids = game_ids if game_ids is not None else [g['id'] for g in core.catalog()]
    return sum(core.game(i)['iso']['size'] for i in ids)


def status_text(have, size, bytes_per_second):
    """Texto de progreso: «Descargando el disco: 120 MB de 331 MB — 2,4 MB/s — faltan unos 2 min».
    bytes_per_second es None mientras todavía no hay una medición. Mismo formato que Format-CpDownloadStatus."""
    text = 'Descargando el disco: %s de %s' % (core.format_size(have), core.format_size(size))
    if bytes_per_second is None:
        return text + ' — calculando el tiempo…'
    bps = float(bytes_per_second)
    if bps >= 1 << 20:
        speed = ('%.1f MB/s' % (bps / (1 << 20))).replace('.', ',')
    else:
        speed = '%.0f KB/s' % max(1, bps / 1024)
    if bps < 1:
        return '%s — %s' % (text, speed)
    left = math.ceil((size - have) / bps)
    if left < 60:
        eta = 'faltan menos de 1 min'
    elif left < 3600:
        eta = 'faltan unos %d min' % math.ceil(left / 60)
    else:
        m = math.ceil(left / 60)
        eta = 'faltan unas %d h %02d min' % (m // 60, m % 60)
    return '%s — %s — %s' % (text, speed, eta)


class Response:
    def __init__(self, status, stream=None):
        self.status, self.stream = status, stream

    def close(self):
        if self.stream is not None:
            self.stream.close()


def open_http(url, offset, timeout):
    """Transporte real (sigue redirecciones). Con offset > 0 pide el resto del archivo (206);
    un servidor sin Range responde 200 con todo."""
    headers = {'User-Agent': USER_AGENT}
    if offset:
        headers['Range'] = 'bytes=%d-' % offset
    try:
        r = urllib.request.urlopen(urllib.request.Request(url, headers=headers), timeout=timeout)
    except urllib.error.HTTPError as e:
        e.close()
        return Response(e.code)
    return Response(r.status, r)


def sha1_file(path):
    h = hashlib.sha1()
    with open(path, 'rb') as f:
        for chunk in iter(lambda: f.read(1 << 20), b''):
            h.update(chunk)
    return h.hexdigest()


def is_valid(gid, path):
    """True si el archivo tiene el tamaño y el SHA-1 del disco del juego."""
    iso = core.game(gid)['iso']
    return os.path.isfile(path) and os.path.getsize(path) == iso['size'] and sha1_file(path) == iso['sha1'].lower()


def download_iso(gid, folder, on_progress=None, cancel=None, transport=open_http, retry_delay=2):
    """Descarga el disco del juego a folder y devuelve su ruta. Si ya está descargado y verificado no lo
    vuelve a bajar. on_progress recibe (porcentaje, texto); cancel es un threading.Event (al cancelar se
    borra lo descargado a medias)."""
    s = settings()
    g = core.game(gid)
    size = g['iso']['size']
    target = os.path.join(folder, g['iso']['file'])
    part = target + '.part'
    url = iso_url(gid)
    progress = on_progress or (lambda p, t: None)
    cancelled = lambda: cancel is not None and cancel.is_set()  # noqa: E731

    os.makedirs(folder, exist_ok=True)
    if is_valid(gid, target):
        progress(100, '%s: disco ya descargado.' % g['name'])
        return target

    log('Info', 'Descargando %s desde %s' % (gid, url))
    failures = 0
    samples = collections.deque()   # (instante, bytes): velocidad de los últimos 5 s
    try:
        while True:
            have = os.path.getsize(part) if os.path.exists(part) else 0
            if have > size:
                os.remove(part)
                have = 0
            if have == size:
                break
            if cancelled():
                raise Cancelled()
            before = have
            try:
                r = transport(url, have, s['timeoutSeconds'])
                samples.clear()   # tras un corte o una espera, se vuelve a medir
                try:
                    if r.status == 200:
                        have = 0
                    elif r.status != 206:
                        raise OSError('el servidor respondió HTTP %d' % r.status)
                    last = 0.0
                    with open(part, 'ab' if have else 'wb') as out:
                        while True:
                            chunk = r.stream.read(262144)
                            if not chunk:
                                break
                            if cancelled():
                                raise Cancelled()
                            out.write(chunk)
                            have += len(chunk)
                            if have > size:
                                raise CpError('3DM-DSC-002', game=g['name'], reason='es más grande que el original')
                            now = time.monotonic()
                            if now - last >= 0.25:
                                last = now
                                samples.append((now, have))
                                while len(samples) > 1 and now - samples[0][0] > 5:
                                    samples.popleft()
                                dt = now - samples[0][0]
                                bps = (have - samples[0][1]) / dt if dt >= 1 else None
                                progress(int(97 * have / size), status_text(have, size, bps))
                finally:
                    r.close()
            except (Cancelled, CpError):
                raise
            except (OSError, socket.timeout, ValueError) as e:
                failures += 1
                log('Warn', 'Descarga de %s interrumpida (intento %d): %s' % (gid, failures, e))
                if failures >= s['retries']:
                    raise CpError('3DM-DSC-001', e, game=g['name'], detail=str(e))
                progress(int(97 * have / size), 'Se cortó la descarga del disco. Reintentando…')
                time.sleep(min(10, retry_delay * failures))
                continue
            if have > before:
                failures = 0
            else:
                failures += 1
                if failures >= s['retries']:
                    raise CpError('3DM-DSC-001', game=g['name'], detail='el servidor no envió datos')
        progress(98, 'Verificando el disco descargado…')
        if sha1_file(part) != g['iso']['sha1'].lower():
            raise CpError('3DM-DSC-002', game=g['name'], reason='la suma de verificación no coincide')
        os.replace(part, target)
        log('Info', 'Disco de %s descargado y verificado: %s' % (gid, target))
        progress(100, 'Disco descargado y verificado.')
        return target
    except (Cancelled, CpError) as e:
        # Si solo se cortó la conexión (3DM-DSC-001) queda el .part para reanudar la próxima vez.
        if isinstance(e, Cancelled) or e.code == '3DM-DSC-002':
            try:
                os.remove(part)
            except OSError:
                pass
        raise


def remove_downloaded(root, path):
    """Borra un disco descargado (y su carpeta si queda vacía). Solo toca archivos de la carpeta de descargas."""
    folder = download_folder(root)
    if os.path.normcase(os.path.abspath(os.path.dirname(path))) != os.path.normcase(os.path.abspath(folder)):
        return
    try:
        os.remove(path)
    except OSError:
        pass
    try:
        os.rmdir(folder)
    except OSError:
        pass

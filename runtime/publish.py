#!/usr/bin/env python3
"""Publica dist/CreadorPeliculasRuntime-<versión>.zip en Google Drive (equivalente a publish.ps1).

Uso:  python3 -I runtime/publish.py [--version X.Y.Z]

Lee release.json (subcarpeta de Drive relativa a la raíz, keep_versions) y
release.local.json (ignorado por git, uno por equipo): drive_root = carpeta local
de Google Drive, o rclone_remote (p. ej. "gdrive:") en el Steam Deck sin cliente
de Drive. Copia vía .part y verifica el SHA-256 (con rclone: copyto + check),
escribe <zip>.sha256 («<hash>  <archivo>») y borra versiones viejas de este
paquete más allá de keep_versions. Sin configuración local, no hace nada.
"""
import hashlib, json, os, re, subprocess, sys, tempfile

here = os.path.dirname(os.path.abspath(__file__))
repo = os.path.dirname(here)


def sha256(path):
    h = hashlib.sha256()
    with open(path, 'rb') as f:
        for chunk in iter(lambda: f.read(1 << 20), b''):
            h.update(chunk)
    return h.hexdigest()


def vkey(v):
    return tuple(int(x) for x in v.split('.'))


def main(argv):
    version = None
    if argv[:1] == ['--version'] and len(argv) == 2:
        version = argv[1]
    elif argv:
        print('Uso: publish.py [--version X.Y.Z]', file=sys.stderr)
        return 2
    if not version:
        with open(os.path.join(here, 'VERSION'), encoding='utf-8') as f:
            version = f.read().strip()

    with open(os.path.join(repo, 'release.json'), encoding='utf-8') as f:
        cfg = json.load(f)
    drive = cfg.get('targets', {}).get('drive') or {}
    if not drive.get('enabled'):
        print('Drive deshabilitado en release.json; no se publica.')
        return 0
    local_path = os.path.join(repo, 'release.local.json')
    if not os.path.isfile(local_path):
        print('Falta release.local.json (drive_root o rclone_remote de este equipo); no se publica en Drive.')
        return 0
    with open(local_path, encoding='utf-8') as f:
        local = json.load(f)

    game = cfg['game']
    name = '%s-%s.zip' % (game, version)
    src = os.path.join(here, 'dist', name)
    if not os.path.isfile(src):
        print('No existe %s. Ejecutá build.sh primero.' % src, file=sys.stderr)
        return 1
    digest = sha256(src)
    sub = drive['subfolder'].strip('/')
    keep = int(drive.get('keep_versions') or 1)
    pattern = re.compile('^' + re.escape(game) + r'-(\d+(?:\.\d+)+)\.zip(?:\.sha256)?$')

    if local.get('drive_root'):
        dest = os.path.join(local['drive_root'], *sub.split('/'))
        print('==> Publicando en Google Drive: %s' % dest)
        os.makedirs(dest, exist_ok=True)
        part = os.path.join(dest, name + '.part')
        with open(src, 'rb') as a, open(part, 'wb') as b:
            for chunk in iter(lambda: a.read(1 << 20), b''):
                b.write(chunk)
        if sha256(part) != digest:
            os.remove(part)
            print('El SHA-256 de la copia en Drive no coincide.', file=sys.stderr)
            return 1
        os.replace(part, os.path.join(dest, name))
        with open(os.path.join(dest, name + '.sha256'), 'w', encoding='utf-8', newline='') as f:
            f.write('%s  %s' % (digest, name))
        existing = os.listdir(dest)
        remove = lambda f: os.remove(os.path.join(dest, f))
    elif local.get('rclone_remote'):
        dest = local['rclone_remote'] + sub
        print('==> Publicando con rclone: %s' % dest)
        subprocess.run(['rclone', 'copyto', src, dest + '/' + name], check=True)
        subprocess.run(['rclone', 'check', '--one-way', os.path.dirname(src), dest, '--include', name], check=True)
        with tempfile.TemporaryDirectory() as tmp:
            side = os.path.join(tmp, name + '.sha256')
            with open(side, 'w', encoding='utf-8', newline='') as f:
                f.write('%s  %s' % (digest, name))
            subprocess.run(['rclone', 'copyto', side, dest + '/' + name + '.sha256'], check=True)
        existing = subprocess.run(['rclone', 'lsf', '--files-only', dest], check=True,
                                  capture_output=True, text=True).stdout.split()
        remove = lambda f: subprocess.run(['rclone', 'deletefile', dest + '/' + f], check=True)
    else:
        print('release.local.json no tiene drive_root ni rclone_remote; no se publica en Drive.')
        return 0
    print('   %s  %s' % (name, digest))

    # Versiones viejas: solo archivos de este paquete (<game>-X.Y.Z.zip[.sha256]).
    versions = sorted({m.group(1) for m in map(pattern.match, existing) if m}, key=vkey, reverse=True)
    for old in versions[keep:]:
        for f in ('%s-%s.zip' % (game, old), '%s-%s.zip.sha256' % (game, old)):
            if f in existing:
                remove(f)
                print('   Borrado (versión vieja): %s' % f)
    print('==> Listo: %s/%s' % (dest, name))
    return 0


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))

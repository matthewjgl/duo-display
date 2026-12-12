#!/usr/bin/env python3
"""Stage, write or validate the Finder layout of a SideExtend installer volume.

  stage    <staging folder> <volume>   before hdiutil makehybrid
  write    <mounted volume> <volume>   on the privately mounted writable image
  validate <mounted volume> <volume>   on that image, or after attaching a DMG

Release tooling only. Run it with build/release-tools/bin/python, which holds
the packages pinned in requirements-dmg.txt. Nothing here ships in an app.
"""
import argparse
from contextlib import contextmanager
import os
from pathlib import Path
import plistlib
import re
import stat
import struct
import subprocess
import sys

HERE = Path(__file__).resolve().parent
REQUIREMENTS = HERE / 'requirements-dmg.txt'
ARTWORK = HERE / 'dmg_background.swift'
SETUP = ('/usr/bin/python3 -m venv build/release-tools && '
         'build/release-tools/bin/pip install -r scripts/release/requirements-dmg.txt')

# AppKit frame (bottom-left origin): the 400-point canvas plus the 32-point
# title bar. The top edge sits 120 points below the top of a 900-point display.
WINDOW_BOUNDS = '{{200, 348}, {660, 432}}'
BACKGROUND = '.background/background.tiff'
BACKGROUND_SIZES = [(660, 400), (1320, 800)]
CENTERS = {'app': (164, 189), 'Applications': (496, 189)}
HIDDEN_CHROME = ('ShowToolbar', 'ShowStatusBar', 'ShowPathbar', 'ShowSidebar',
                 'ContainerShowSidebar', 'ShowTabView', 'PreviewPaneVisibility')
# Kept at the volume root for the GPL, but out of the installer window.
HIDDEN_FILES = ('LICENSE',)
# makehybrid sizes the volume to its contents, leaving no free space. A staged
# placeholder reserves the blocks the final .DS_Store is rewritten into.
STORE_RESERVE = 64 * 1024
PRIVATE_PATHS = (b'/Users/', b'/private/', b'/var/folders/', b'/tmp/')


class LayoutError(Exception):
    pass


def require_tools():
    from importlib.metadata import PackageNotFoundError, version
    for pin in REQUIREMENTS.read_text().split():
        name, pinned = pin.split('==')
        try:
            found = version(name)
        except PackageNotFoundError:
            found = 'nothing'
        if found != pinned:
            raise LayoutError(f'{name} {pinned} is required, found {found}. Set up the release tools: {SETUP}')


def finder_entries(app, alias):
    """Every record the installer's .DS_Store holds, keyed by (file, code)."""
    def location(center):
        return struct.pack('>IIII', *center, 0xFFFFFFFF, 0xFFFF0000)
    window = {'WindowBounds': WINDOW_BOUNDS, **{key: False for key in HIDDEN_CHROME}}
    icons = {
        'viewOptionsVersion': 1, 'arrangeBy': 'none', 'iconSize': 136.0, 'textSize': 13.0,
        'labelOnBottom': True, 'showItemInfo': False, 'showIconPreview': True,
        'backgroundType': 2, 'backgroundImageAlias': alias,
        # Finder ignores the icon view (including its image and icon size)
        # when the fallback RGB fields are absent.
        'backgroundColorRed': 8 / 255, 'backgroundColorGreen': 14 / 255,
        'backgroundColorBlue': 34 / 255,
        'gridOffsetX': 0.0, 'gridOffsetY': 0.0, 'gridSpacing': 100.0,
        'scrollPositionX': 0.0, 'scrollPositionY': 0.0,
    }
    return {
        ('.', b'bwsp'): (b'blob', window),
        ('.', b'icvl'): (b'type', b'icnv'),
        ('.', b'icvp'): (b'blob', icons),
        ('.', b'vSrn'): (b'long', 1),
        (app, b'Iloc'): (b'blob', location(CENTERS['app'])),
        ('Applications', b'Iloc'): (b'blob', location(CENTERS['Applications'])),
    }


@contextmanager
def raw_records():
    # Read Finder records as bytes. ds_store's codecs would otherwise decode
    # any bookmark or plist while iterating and fail before validation runs.
    from ds_store.store import codecs
    saved = dict(codecs)
    codecs.clear()
    try:
        yield
    finally:
        codecs.update(saved)


def read_store(path):
    from ds_store import DSStore
    records = {}
    with raw_records(), DSStore.open(str(path), 'r') as store:
        # These six records fit in a single leaf. Finder ignores a store
        # claiming an extra tree level even when ds_store can read it.
        if store._nodes != 1 or store._levels != 0:
            raise LayoutError('Expected a single Finder metadata leaf at depth zero')
        for entry in store:
            value = bytes(entry.value) if isinstance(entry.value, (bytes, bytearray)) else entry.value
            if entry.code in (b'bwsp', b'icvp'):
                value = plistlib.loads(value)
            records[(entry.filename, entry.code)] = (entry.type, value)
    return records


def write_store(path, records):
    from ds_store import DSStore
    # ds_store 1.3.1's initial_entries option writes depth 1 for a leaf.
    # Inserting into an empty store writes the depth 0 Finder expects.
    with raw_records(), DSStore.open(str(path), 'w+') as store:
        for (name, code), (kind, value) in records.items():
            if isinstance(value, dict):
                value = plistlib.dumps(value, fmt=plistlib.FMT_BINARY)
            store[name][code] = (kind, value)


def background_alias(root, volume):
    from mac_alias import Alias
    # for_file measures the target against the resolved mount point, so the
    # temporary directory's /var -> /private/var link must be resolved too.
    alias = Alias.for_file(os.path.realpath(root / BACKGROUND))
    # for_file records the private mount point. Finder resolves by volume name
    # and creation date; this path is the portable fallback.
    alias.volume.posix_path = f'/Volumes/{volume}'
    return alias.to_bytes()


def volume_created(root):
    from mac_alias import osx
    mount = osx.statfs(str(root)).f_mntonname
    return osx.getattrlist(mount, [osx.ATTR_CMN_CRTIME, 0, 0, 0, 0], 0)[0]


def stage(root, volume):
    background = root / BACKGROUND
    background.parent.mkdir(exist_ok=True)
    subprocess.run(['/usr/bin/swift', str(ARTWORK), str(background), volume], check=True)
    (root / '.DS_Store').write_bytes(bytes(STORE_RESERVE))


def write(root, volume):
    for name in HIDDEN_FILES:
        os.chflags(root / name, os.lstat(root / name).st_flags | stat.UF_HIDDEN)
    write_store(root / '.DS_Store', finder_entries(f'{volume}.app', background_alias(root, volume)))


def alias_problems(root, volume, data):
    from mac_alias import Alias
    alias = Alias.from_bytes(data)
    background = os.stat(root / BACKGROUND)
    folder = os.stat((root / BACKGROUND).parent)
    expected = {
        'volume name': volume, 'volume path': f'/Volumes/{volume}', 'target path': '/' + BACKGROUND,
        'target file id': background.st_ino, 'target folder id': folder.st_ino,
    }
    actual = {
        'volume name': alias.volume.name, 'volume path': alias.volume.posix_path,
        'target path': alias.target.posix_path,
        'target file id': alias.target.cnid, 'target folder id': alias.target.folder_cnid,
    }
    problems = [f'background alias {key} is {actual[key]!r}, expected {value!r}'
                for key, value in expected.items() if actual[key] != value]
    if abs((alias.volume.creation_date - volume_created(root)).total_seconds()) >= 1:
        problems.append('background alias names a different volume')
    return problems


def background_sizes(path):
    info = subprocess.run(['/usr/bin/tiffutil', '-info', str(path)], capture_output=True, text=True).stdout
    return [(int(w), int(h)) for w, h in re.findall(r'Image Width: (\d+) Image Length: (\d+)', info)]


def validate(root, volume):
    app = f'{volume}.app'
    problems = []
    visible = sorted(name for name in os.listdir(root) if not name.startswith('.')
                     and not os.lstat(root / name).st_flags & stat.UF_HIDDEN)
    if visible != sorted([app, 'Applications']):
        problems.append(f'visible items are {visible}, expected only {app} and Applications')
    if (root / app).is_symlink() or not (root / app).is_dir():
        problems.append(f'{app} is not the app bundle')
    if not (root / 'Applications').is_symlink() or os.readlink(root / 'Applications') != '/Applications':
        problems.append('Applications is not a symbolic link to /Applications')
    for name in HIDDEN_FILES:
        if not (root / name).is_file() or (root / name).is_symlink():
            problems.append(f'{name} is missing from the volume root')
    background = root / BACKGROUND
    if not background.is_file() or background_sizes(background) != BACKGROUND_SIZES:
        problems.append(f'{BACKGROUND} is not a {BACKGROUND_SIZES} TIFF')
    store = root / '.DS_Store'
    if not store.is_file():
        raise LayoutError('; '.join(problems + ['.DS_Store is missing']))
    leaked = [p.decode() for p in PRIVATE_PATHS if p in store.read_bytes()]
    if leaked:
        problems.append(f'.DS_Store records local paths under {leaked}')
    records = read_store(store)
    alias = records.get(('.', b'icvp'), (None, {}))[1].get('backgroundImageAlias')
    if not alias:
        problems.append('background alias is missing')
    elif background.is_file():
        problems.extend(alias_problems(root, volume, alias))
    expected = finder_entries(app, alias)
    for key in sorted(set(records) | set(expected)):
        if records.get(key) != expected.get(key):
            problems.append(f'{key[0]} {key[1].decode()} is {records.get(key)!r}, expected {expected.get(key)!r}')
    if problems:
        raise LayoutError('; '.join(problems))


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('step', choices=['stage', 'write', 'validate'])
    parser.add_argument('root', type=Path)
    parser.add_argument('volume', help='Volume name; the app is <volume>.app')
    args = parser.parse_args()
    try:
        require_tools()
        {'stage': stage, 'write': write, 'validate': validate}[args.step](args.root, args.volume)
    except LayoutError as error:
        sys.exit(f'Installer layout: {error}')
    if args.step == 'validate':
        print(f'Installer layout verified: {args.root}')


if __name__ == '__main__':
    main()

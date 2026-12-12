#!/usr/bin/env python3
"""Explicit local build/notarization and GitHub draft/release pipeline. No CI secrets."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile
from urllib.parse import urlsplit
import xml.etree.ElementTree as ET

ROOT = Path(__file__).resolve().parents[2]
REPO = 'matthewjgl/duo-display'
TEAM = '23222L722A'
ACCOUNT = 'com.matthewjgl.duodisplay.sparkle'
IDENTITY = f'Developer ID Application: Matthew Gonzalez ({TEAM})'
PRODUCTS = [
    ('OpenSidecarMac', 'SideExtend', 'com.matthewjgl.duodisplay.mac', 'appcast.xml', '14.0'),
    ('OpenSidecarMacReceiver', 'SideExtend Receiver', 'com.matthewjgl.duodisplay.mac.receiver', 'appcast-receiver.xml', '12.0'),
]
LEGACY_PRODUCTS = [
    (scheme, product.replace('SideExtend', 'Duo Display'), bundle, feed, minimum)
    for scheme, product, bundle, feed, minimum in PRODUCTS
]


def products_for(metadata):
    """Resume historical frozen candidates without changing their product names."""
    return PRODUCTS if metadata.get('brand') == 'SideExtend' else LEGACY_PRODUCTS


def preserve_download_aliases(out, metadata):
    """Keep previous latest/download filenames serving the identical signed DMG."""
    if metadata.get('brand') != 'SideExtend':
        return
    for primary, legacy in [('SideExtend.dmg', 'DuoDisplay.dmg'),
                            ('SideExtendReceiver.dmg', 'DuoDisplayReceiver.dmg')]:
        shutil.copy2(out / primary, out / legacy)
        metadata['assets'][legacy] = sha(out / legacy)


def archive_frozen_source(out, source_hashes, destination):
    """Package approved inputs only, never test output or local release evidence."""
    with tempfile.TemporaryDirectory(prefix='sideextend-source-') as tmp:
        source = Path(tmp) / 'source'
        for name, digest in source_hashes.items():
            relative = Path(name)
            if relative.is_absolute() or '..' in relative.parts:
                raise RuntimeError(f'Invalid frozen source path: {name}')
            original = out / 'source' / relative
            if sha(original) != digest:
                raise RuntimeError(f'Frozen source changed: {name}')
            target = source / relative
            target.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(original, target)
        run('ditto', '-c', '-k', '--sequesterRsrc', '--keepParent', str(source), str(destination))


def create_disk_image(stage, destination, volume, finder_layout=False):
    # Avoid folder-image creation's automatic mount/unmount cycle, which can be
    # vetoed by unrelated Disk Arbitration clients. Build HFS+ directly, then
    # inspect a privately mounted writable copy before producing a normal UDIF
    # compressed DMG readable by both supported Mac deployment targets.
    with tempfile.TemporaryDirectory(prefix='sideextend-image-') as tmp:
        if finder_layout:
            installer_layout('stage', stage, volume)
        raw = Path(tmp) / 'source.dmg'
        # Tell Finder to open the installer window when the user mounts the DMG.
        open_folder = ['-hfs-openfolder', str(stage)] if finder_layout else []
        run('hdiutil', 'makehybrid', '-hfs', '-hfs-volume-name', volume,
            *open_folder, '-o', str(raw), str(stage))
        writable = Path(tmp) / 'working.dmg'
        run('hdiutil', 'convert', str(raw), '-format', 'UDRW', '-o', str(writable))
        mount = Path(tmp) / 'mounted'
        mount.mkdir()
        run('hdiutil', 'attach', '-readwrite', '-nobrowse', '-noautoopen', '-mountpoint', str(mount), str(writable))
        try:
            # The HFS+ builder can synthesize FinderInfo on Mach-O helpers.
            # Remove only that packaging detritus, never the signature/ticket or
            # quarantine attributes, then verify the unchanged signed bundle.
            for app in mount.glob('*.app'):
                clear_finder_metadata(app)
                run('codesign', '--verify', '--deep', '--strict', str(app))
            if finder_layout:
                installer_layout('write', mount, volume)
                installer_layout('validate', mount, volume)
        finally:
            # A clean unmount flushes just this image. A system-wide sync can
            # wait indefinitely for an unrelated external or network volume.
            try:
                run('hdiutil', 'detach', str(mount))
            except subprocess.CalledProcessError:
                # An inventory client can hold the private mount open. Clean
                # it up, but do not ship an image that required a forced eject.
                run('hdiutil', 'detach', '-force', str(mount))
                raise
        run('hdiutil', 'convert', str(writable), '-format', 'UDZO', '-o', str(destination))


def installer_layout(step, root, volume):
    """Finder window metadata, written with release-only Python packages."""
    python = ROOT / 'build/release-tools/bin/python'
    if not python.is_file():
        raise RuntimeError('Installer layout tools are missing. Set them up with: /usr/bin/python3 -m venv '
                           'build/release-tools && build/release-tools/bin/pip install -r scripts/release/requirements-dmg.txt')
    run(str(python), '-I', str(Path(__file__).with_name('dmg_layout.py')), step, str(root), volume)


def clear_finder_metadata(app):
    # Apple's bundled Python may omit the os extended-attribute functions.
    run('/usr/bin/xattr', '-dr', 'com.apple.FinderInfo', str(app))


def stage_distribution_app(app, stage):
    """Resume packaging without merging pre-existing framework symlinks."""
    target = stage / app.name
    if target.is_symlink():
        target.unlink()
    elif target.exists():
        shutil.rmtree(target)
    run('ditto', '--rsrc', '--extattr', str(app), str(target))


def run(*args, cwd=ROOT, log=None):
    if log:
        with open(log, 'w') as output:
            result = subprocess.run(args, cwd=cwd, stdout=output, stderr=subprocess.STDOUT)
        if result.returncode:
            raise RuntimeError(f'{args[0]} failed; inspect {log}')
        return ''
    return subprocess.check_output(args, cwd=cwd, text=True).strip()


def sha(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


def save(path, data):
    path.write_text(json.dumps(data, indent=2) + '\n')


def tools(derived):
    return derived / 'SourcePackages/artifacts/sparkle/Sparkle/bin'


def verify_distribution_signature(app):
    framework = app / 'Contents/Frameworks/Sparkle.framework'
    nested = framework / 'Versions/B'
    targets = [nested / 'Updater.app', nested / 'Autoupdate',
               nested / 'XPCServices/Downloader.xpc', nested / 'XPCServices/Installer.xpc',
               framework, app]
    for target in targets:
        run('codesign', '--verify', '--deep', '--strict', str(target))
        for arch in ('arm64', 'x86_64'):
            signature = subprocess.run(['codesign', '-dv', '--verbose=4', '--arch', arch, str(target)],
                                       capture_output=True, text=True, check=True).stderr
            if (f'TeamIdentifier={TEAM}' not in signature or IDENTITY not in signature
                    or 'runtime' not in signature or 'Timestamp=' not in signature
                    or '(adhoc' in signature):
                raise RuntimeError(f'Invalid distribution signing or timestamp: {target} ({arch})')


def export_distributions(out):
    options = out / 'ExportOptions-developer-id.plist'
    options.write_bytes(plistlib.dumps({'destination': 'export', 'method': 'developer-id',
        'signingStyle': 'manual', 'signingCertificate': 'Developer ID Application',
        'teamID': TEAM, 'manageAppVersionAndBuildNumber': False}))
    metadata = json.loads((out / 'release.json').read_text())
    for scheme, product, _, _, _ in products_for(metadata):
        destination = out / 'distribution' / scheme
        app = destination / f'{product}.app'
        if not app.exists():
            run('xcodebuild', '-exportArchive', '-archivePath', str(out / f'{scheme}.xcarchive'),
                '-exportPath', str(destination), '-exportOptionsPlist', str(options),
                log=out / f'{scheme}-export.log')
        verify_distribution_signature(app)


def validate_feed(path, version, build, asset):
    ns = '{http://www.andymatuschak.org/xml-namespaces/sparkle}'
    tree = ET.parse(path)
    item = tree.find('./channel/item')
    if item is None:
        raise RuntimeError('Appcast has no update')
    enclosure = item.find('enclosure')
    if enclosure is None or not enclosure.get(ns + 'edSignature'):
        raise RuntimeError('Appcast archive signature is missing')
    url = f'https://github.com/{REPO}/releases/download/v{version}/{asset.name}'
    if enclosure.get('url') != url or int(enclosure.get('length')) != asset.stat().st_size:
        raise RuntimeError('Appcast download identity or size mismatch')
    if item.findtext(ns + 'version') != build:
        raise RuntimeError('Appcast build number mismatch')


def build_order(value):
    parts = tuple(int(p) for p in value.split('.'))
    return parts + (0,) * (3 - len(parts))


def check_increasing_build(build):
    response = subprocess.run(['gh', 'api', f'repos/{REPO}/releases/latest'], capture_output=True, text=True)
    if response.returncode:
        if '404' in response.stderr:
            return  # No stable release yet (including the first repository setup).
        raise RuntimeError('Cannot verify the previous release; check GitHub authentication before preparing an update.')
    latest = json.loads(response.stdout)
    manifests = [a for a in latest['assets'] if a['name'] == 'release.json']
    if len(manifests) != 1:
        raise RuntimeError('Latest release has no unique release manifest; inspect it before choosing a build number.')
    previous = json.loads(run('gh', 'api', '-H', 'Accept: application/octet-stream',
                              f'repos/{REPO}/releases/assets/{manifests[0]["id"]}'))
    if build_order(build) <= build_order(previous['build']):
        raise RuntimeError(f'Build must increase beyond {previous["build"]}, including across marketing versions.')


def remote_relay_url(value):
    """Validate the public endpoint supplied by the release operator."""
    try:
        url = urlsplit(value)
        host = url.hostname or ''
        valid_host = re.fullmatch(r'(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z](?:[a-z0-9-]{0,61}[a-z0-9])?', host)
        if (url.scheme == 'wss' and url.path == '/v1/relay' and valid_host
                and not host.endswith(('.localhost', '.local')) and len(host) <= 253
                and url.netloc.lower() in (host, f'{host}:443')
                and not url.query and not url.fragment and value == url.geturl()):
            return value
    except ValueError:
        pass
    raise argparse.ArgumentTypeError('Use wss://<public hostname>/v1/relay on HTTPS port 443')


def freeze_source(source):
    source.mkdir()
    # Include only explicit app/build sources; exclude working notes, .env, websites and artifacts.
    paths = ['Mac', 'MacReceiver', 'Shared', 'iOS', 'iOSWidget', 'iOSShare', 'MacTests', 'iOSUITests', 'project.yml', 'LICENSE']
    hashes = {}
    for name in paths:
        p = ROOT / name
        candidates = p.rglob('*') if p.is_dir() else [p]
        for f in candidates:
            if not f.is_file() or f.name == '.DS_Store' or f.suffix in ('.p8', '.p12', '.key'):
                continue
            if f.name == 'Info.plist':  # regenerated from the frozen spec
                continue
            rel = f.relative_to(ROOT)
            target = source / rel
            target.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(f, target)
            hashes[str(rel)] = sha(target)
    return hashes


def prepare(args):
    if not args.remote_relay:
        print('No default relay configured. A fresh Mac install will need a relay address for Away from Home.', file=sys.stderr)
    check_increasing_build(args.build)
    out = ROOT / 'build/releases' / f'{args.version}-{args.build}'
    if out.exists():
        raise RuntimeError(f'{out} already exists. Resume notarization with the recorded request ID; do not overwrite a frozen candidate.')
    out.mkdir(parents=True)
    source = out / 'source'
    hashes = freeze_source(source)
    save(out / 'source-sha256.json', hashes)
    snapshot = hashlib.sha256(json.dumps(hashes, sort_keys=True).encode()).hexdigest()
    metadata = {'version': args.version, 'build': args.build, 'team': TEAM, 'brand': 'SideExtend',
                'repository': REPO, 'source_snapshot': snapshot, 'state': 'preparing', 'assets': {}}
    if args.remote_relay:
        metadata['remote_relay'] = args.remote_relay
    save(out / 'release.json', metadata)
    env = os.environ.copy()
    env['DEVELOPMENT_TEAM'] = TEAM
    subprocess.run(['xcodegen', 'generate'], cwd=source, env=env, check=True)
    derived = out / 'DerivedData'
    for scheme, product, bundle, feed, minimum in products_for(metadata):
        archive = out / f'{scheme}.xcarchive'
        relay_setting = [f'SIDEEXTEND_REMOTE_RELAY={args.remote_relay or ""}'] if scheme == 'OpenSidecarMac' else []
        run('xcodebuild', '-project', str(source / 'OpenSidecar.xcodeproj'), '-scheme', scheme,
            '-configuration', 'Release', '-destination', 'generic/platform=macOS',
            '-derivedDataPath', str(derived), '-archivePath', str(archive),
            f'MARKETING_VERSION={args.version}', f'CURRENT_PROJECT_VERSION={args.build}',
            f'DEVELOPMENT_TEAM={TEAM}', 'CODE_SIGN_STYLE=Manual', f'CODE_SIGN_IDENTITY={IDENTITY}',
            'ARCHS=arm64 x86_64', 'ONLY_ACTIVE_ARCH=NO', 'OTHER_CODE_SIGN_FLAGS=--timestamp',
            *relay_setting, 'archive', log=out / f'{scheme}-archive.log')
        app = archive / 'Products/Applications' / f'{product}.app'
        info = plistlib.loads((app / 'Contents/Info.plist').read_bytes())
        assert info['CFBundleIdentifier'] == bundle
        assert info['CFBundleVersion'] == args.build
        assert info['CFBundleShortVersionString'] == args.version
        assert info['SUFeedURL'] == f'https://github.com/{REPO}/releases/latest/download/{feed}'
        if scheme == 'OpenSidecarMac' and info.get('SideExtendRemoteRelay', '') != (args.remote_relay or ''):
            raise RuntimeError('The archived Mac sender relay differs from the release configuration')
        public_key = run(str(tools(derived) / 'generate_keys'), '--account', ACCOUNT, '-p')
        assert info['SUPublicEDKey'] == public_key
        run('codesign', '--verify', '--deep', '--strict', str(app))
        signature = subprocess.run(['codesign', '-dv', '--verbose=4', str(app)], capture_output=True, text=True, check=True).stderr
        assert f'TeamIdentifier={TEAM}' in signature and 'runtime' in signature
        assert IDENTITY in signature
        archs = run('lipo', '-archs', str(app / 'Contents/MacOS' / product))
        assert 'arm64' in archs and 'x86_64' in archs
    export_distributions(out)
    metadata['state'] = 'awaiting-notarization'
    save(out / 'release.json', metadata)
    if args.build_only:
        print(f'Signed archives prepared at {out}; notarization is pending. Nothing published.')
    else:
        finish_notarization(out, args.profile)


def notarize(path, record, profile):
    request_file = record.with_name(record.name + '-request.json')
    status_file = record.with_name(record.name + '-status.json')
    if request_file.exists():
        request = json.loads(request_file.read_text())
    else:
        request = json.loads(run('xcrun', 'notarytool', 'submit', str(path),
                                 '--keychain-profile', profile, '--output-format', 'json'))
        save(request_file, request)
    # Keep every submission ID. Re-running resumes the same request, not another upload.
    status = json.loads(run('xcrun', 'notarytool', 'info', request['id'], '--keychain-profile',
                            profile, '--output-format', 'json'))
    if status.get('status') == 'In Progress':
        status = json.loads(run('xcrun', 'notarytool', 'wait', request['id'], '--keychain-profile',
                                profile, '--output-format', 'json', '--timeout', '20m'))
    save(status_file, status)
    if status.get('status') != 'Accepted':
        raise RuntimeError(f'Apple notarization is {status.get("status")}; inspect request {request["id"]}. Do not resubmit blindly.')


def finish_notarization(out, profile):
    metadata = json.loads((out / 'release.json').read_text())
    if metadata['state'] not in ('awaiting-notarization', 'awaiting-feed-signing', 'ready-for-draft'):
        raise RuntimeError('Signed archive preparation is incomplete')
    export_distributions(out)
    metadata['distribution_packaging'] = 'Xcode Developer ID export, including nested Sparkle helpers'
    args = argparse.Namespace(version=metadata['version'], build=metadata['build'])
    source = out / 'source'
    derived = out / 'DerivedData'
    prepared_feeds = []
    for scheme, product, bundle, feed, minimum in products_for(metadata):
        app = out / 'distribution' / scheme / f'{product}.app'
        zipfile = out / f'{product.replace(" ", "")}-distribution-notary.zip'
        if not zipfile.exists():
            run('ditto', '-c', '-k', '--sequesterRsrc', '--keepParent', str(app), str(zipfile))
        notarize(zipfile, out / f'{scheme}-distribution-app-notary', profile)
        run('xcrun', 'stapler', 'staple', str(app))
        run('xcrun', 'stapler', 'validate', str(app))
        run('spctl', '--assess', '--type', 'execute', '--verbose=2', str(app))
        stage = out / f'{scheme}-dmg-source'
        dmg = out / f'{product.replace(" ", "")}.dmg'
        if not dmg.exists():
            stage.mkdir(exist_ok=True)
            stage_distribution_app(app, stage)
            if not (stage / 'Applications').is_symlink():
                (stage / 'Applications').symlink_to('/Applications')
            (stage / 'LICENSE').write_bytes((source / 'LICENSE').read_bytes())
            create_disk_image(stage, dmg, product, finder_layout=metadata.get('brand') == 'SideExtend')
            run('codesign', '--sign', IDENTITY, '--timestamp', str(dmg))
        notarize(dmg, out / f'{scheme}-dmg-notary', profile)
        run('xcrun', 'stapler', 'staple', str(dmg))
        run('xcrun', 'stapler', 'validate', str(dmg))
        run('codesign', '--verify', '--strict', str(dmg))
        feed_dir = out / f'{scheme}-feed'
        feed_dir.mkdir(exist_ok=True)
        shutil.copy2(dmg, feed_dir / dmg.name)
        prepared_feeds.append((feed, feed_dir, dmg))
    metadata['state'] = 'awaiting-feed-signing'
    save(out / 'release.json', metadata)
    # Finish all Apple-side work before requesting the Sparkle signing key.
    for feed, feed_dir, dmg in prepared_feeds:
        run(str(tools(derived) / 'generate_appcast'), '--account', ACCOUNT, '--maximum-deltas', '0',
            '--download-url-prefix', f'https://github.com/{REPO}/releases/download/v{args.version}/',
            '--link', 'https://myduodisplay.com', '-o', str(out / feed), str(feed_dir))
        validate_feed(out / feed, args.version, args.build, dmg)
        run(str(tools(derived) / 'sign_update'), '--account', ACCOUNT, '--verify', str(out / feed))
        enclosure = ET.parse(out / feed).find('./channel/item/enclosure')
        run(str(tools(derived) / 'sign_update'), '--account', ACCOUNT, '--verify', str(dmg),
            enclosure.get('{http://www.andymatuschak.org/xml-namespaces/sparkle}edSignature'))
        metadata['assets'][dmg.name] = sha(dmg)
        metadata['assets'][feed] = sha(out / feed)
        save(out / 'release.json', metadata)
    preserve_download_aliases(out, metadata)
    metadata['state'] = 'ready-for-draft'
    save(out / 'release.json', metadata)
    print(f'Prepared {out}; source snapshot {metadata["source_snapshot"]}. Nothing published.')


def upload(args):
    out = Path(args.artifact).resolve()
    metadata = json.loads((out / 'release.json').read_text())
    if metadata['state'] != 'ready-for-draft' or metadata['repository'] != REPO:
        raise RuntimeError('Candidate is not ready')
    for name, expected in metadata['assets'].items():
        assert sha(out / name) == expected, f'Changed artifact: {name}'
    if not re.fullmatch(r'[a-fA-F0-9]{40}', args.commit):
        raise RuntimeError('Use an exact 40-character source commit SHA')
    tree = json.loads(run('gh', 'api', f'repos/{REPO}/git/trees/{args.commit}?recursive=1'))
    if tree.get('truncated'):
        raise RuntimeError('Source tree is truncated; cannot verify corresponding source')
    blobs = {entry['path']: entry['sha'] for entry in tree['tree'] if entry['type'] == 'blob'}
    source_hashes = json.loads((out / 'source-sha256.json').read_text())
    for name, digest in source_hashes.items():
        data = (out / 'source' / name).read_bytes()
        git_hash = hashlib.sha1(f'blob {len(data)}\0'.encode() + data).hexdigest()
        if hashlib.sha256(data).hexdigest() != digest or blobs.get(name) != git_hash:
            raise RuntimeError(f'Frozen source differs from release commit: {name}')
    # Corresponding source is included with the exact binary candidate (GPL).
    brand = metadata.get('brand', 'Duo Display')
    source_zip = out / f'{brand.replace(" ", "")}-Source.zip'
    archive_frozen_source(out, source_hashes, source_zip)
    metadata['assets'][source_zip.name] = sha(source_zip)
    if brand == 'SideExtend':
        legacy_source = out / 'DuoDisplay-Source.zip'
        shutil.copy2(source_zip, legacy_source)
        metadata['assets'][legacy_source.name] = sha(legacy_source)
    save(out / 'release.json', metadata)
    notes = Path(args.notes).resolve()
    tag = f'v{metadata["version"]}'
    # Reject an existing tag/release: never overwrite a released artifact/feed.
    existing = subprocess.run(['gh', 'release', 'view', tag, '--repo', REPO], capture_output=True)
    if existing.returncode == 0:
        raise RuntimeError('Release already exists. Inspect it rather than overwriting.')
    run('gh', 'release', 'create', tag, '--repo', REPO, '--target', args.commit,
        '--draft', '--title', f'{brand} {metadata["version"]} ({metadata["build"]})', '--notes-file', str(notes),
        *[str(out / n) for n in metadata['assets']], str(out / 'release.json'))
    print(f'Draft created: https://github.com/{REPO}/releases. Not public and not in the update feed.')


def publish(args):
    # User runs this only after explicit approval to release this exact draft.
    data = json.loads(run('gh', 'release', 'view', args.tag, '--repo', REPO, '--json', 'isDraft,assets,isPrerelease'))
    if not data['isDraft'] or data['isPrerelease']:
        raise RuntimeError('Expected a stable draft')
    required = {'DuoDisplay.dmg', 'DuoDisplayReceiver.dmg', 'appcast.xml', 'appcast-receiver.xml', 'release.json', 'DuoDisplay-Source.zip'}
    assert required <= {a['name'] for a in data['assets']}, 'Draft assets are incomplete'
    with tempfile.TemporaryDirectory(prefix='duo-release-verify-') as tmp:
        run('gh', 'release', 'download', args.tag, '--repo', REPO, '--dir', tmp)
        artifact = Path(tmp)
        manifest = json.loads((artifact / 'release.json').read_text())
        if args.tag != f'v{manifest["version"]}' or manifest['state'] != 'ready-for-draft':
            raise RuntimeError('Draft tag/manifest mismatch')
        if manifest.get('brand') == 'SideExtend':
            branded = {'SideExtend.dmg', 'SideExtendReceiver.dmg', 'SideExtend-Source.zip'}
            if not branded <= set(manifest['assets']):
                raise RuntimeError('Branded draft assets are incomplete')
        for name, digest in manifest['assets'].items():
            if sha(artifact / name) != digest:
                raise RuntimeError(f'Draft asset changed: {name}')
        if manifest.get('brand') == 'SideExtend':
            for primary, legacy in [('SideExtend.dmg', 'DuoDisplay.dmg'),
                                    ('SideExtendReceiver.dmg', 'DuoDisplayReceiver.dmg'),
                                    ('SideExtend-Source.zip', 'DuoDisplay-Source.zip')]:
                if sha(artifact / primary) != sha(artifact / legacy):
                    raise RuntimeError(f'Compatibility download differs: {legacy}')
        for _, product, _, feed, _ in products_for(manifest):
            validate_feed(artifact / feed, manifest['version'], manifest['build'],
                          artifact / f'{product.replace(" ", "")}.dmg')
    run('gh', 'release', 'edit', args.tag, '--repo', REPO, '--draft=false', '--latest')
    print(f'Published https://github.com/{REPO}/releases/tag/{args.tag}')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest='command', required=True)
    p = commands.add_parser('prepare')
    p.add_argument('--version', required=True)
    p.add_argument('--build', required=True)
    p.add_argument('--profile', default='DuoDisplay')
    p.add_argument('--remote-relay', type=remote_relay_url, help='Approved HTTPS relay URL to bundle in the Mac sender')
    p.add_argument('--build-only', action='store_true', help='Freeze and sign archives while notarization credentials are pending')
    p.set_defaults(func=prepare)
    p = commands.add_parser('notarize')
    p.add_argument('--artifact', required=True)
    p.add_argument('--profile', default='DuoDisplay')
    p.set_defaults(func=lambda args: finish_notarization(Path(args.artifact).resolve(), args.profile))
    p = commands.add_parser('draft')
    p.add_argument('--artifact', required=True)
    p.add_argument('--notes', required=True)
    p.add_argument('--commit', required=True, help='Exact source commit already pushed to the Duo repository')
    p.set_defaults(func=upload)
    p = commands.add_parser('publish')
    p.add_argument('--tag', required=True)
    p.set_defaults(func=publish)
    args = parser.parse_args()
    if args.command == 'prepare':
        if not re.fullmatch(r'\d+\.\d+\.\d+', args.version) or not re.fullmatch(r'[1-9]\d{0,3}(?:\.\d{1,2}){0,2}', args.build):
            parser.error('Use a numeric x.y.z version and an Apple-valid numeric build number.')
    args.func(args)


if __name__ == '__main__':
    try:
        main()
    except (RuntimeError, subprocess.CalledProcessError, AssertionError) as error:
        sys.exit(str(error))

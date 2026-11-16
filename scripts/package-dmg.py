#!/usr/bin/env python3
"""Build a clean, drag-install DMG from an explicit app/source allowlist."""
import argparse
import hashlib
import io
import json
import os
import pathlib
import plistlib
import shutil
import subprocess
import tarfile
import tempfile
import urllib.request
import zipfile

ROOT = pathlib.Path(__file__).resolve().parents[1]
SOURCE_SHA = '68ac946032bc53f24aec5c7b15977ee1b1773a77573970b347908105b73756b0'
CORE_SHA = 'f3e8ae41397c08cbf900ce1f7c8a168285d29954e9bca5d84d69a2b2561adfe9'
RUNTIME_FILES = {'settings.json', 'subscription.sealed', 'system-proxy-recovery.json',
                 'application-launch.json', 'owned-core.json', 'config.json', '.DS_Store'}
parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('--app', type=pathlib.Path, help='Use an already built clean application')
args = parser.parse_args()
info = plistlib.loads((ROOT/'Resources/Info.plist').read_bytes())
version = info['CFBundleShortVersionString']
app = args.app.resolve() if args.app else ROOT/'dist'/('AppProxy-'+version+'.app')
if not args.app:
    env = os.environ.copy()
    env['AP_APP_BASENAME'] = app.name
    subprocess.run(['bash', 'scripts/package-app.sh'], cwd=ROOT, env=env, check=True)

# Optional private markers are build-time audit input, never part of the source archive.
markers = [str(pathlib.Path.home()).encode().lower()]
if os.environ.get('AP_PRIVATE_SCAN_FILE'):
    markers += [line.strip().lower() for line in pathlib.Path(os.environ['AP_PRIVATE_SCAN_FILE']).read_bytes().splitlines() if line.strip()]

def scan(data):
    lower = data.lower()
    if any(marker in lower for marker in markers):
        raise RuntimeError('Private build-time marker found; contents withheld, packaging stopped')

def audit_archive(path):
    if path.suffix == '.zip':
        with zipfile.ZipFile(path) as archive:
            for member in archive.infolist():
                if member.is_dir(): continue
                if member.file_size > 150_000_000: raise RuntimeError('Oversized source member')
                scan(member.filename.encode())
                scan(archive.read(member))
    elif path.name.endswith('.tar.gz'):
        with tarfile.open(path) as archive:
            for member in archive.getmembers():
                scan(member.name.encode())
                if member.isfile():
                    if member.size > 150_000_000: raise RuntimeError('Oversized source member')
                    scan(archive.extractfile(member).read())

def audit_tree(directory):
    count = 0
    for path in directory.rglob('*'):
        relative = path.relative_to(directory)
        scan(str(relative).encode())
        if path.is_symlink():
            if relative == pathlib.Path('Applications') and os.readlink(path) == '/Applications': continue
            raise RuntimeError('Unexpected symbolic link in distribution')
        if not path.is_file(): continue
        if path.name in RUNTIME_FILES or path.suffix in {'.log', '.sealed', '.keychain', '.keychain-db'}:
            raise RuntimeError('Runtime or personal-state file in distribution; contents withheld')
        scan(path.read_bytes())
        audit_archive(path)
        count += 1
    return count

def profile_snapshot():
    support = pathlib.Path.home()/'Library/Application Support/AppProxy'
    return {name: hashlib.sha256((support/name).read_bytes()).digest() if (support/name).exists() else None
            for name in ['settings.json', 'subscription.sealed']}

profile_before = profile_snapshot()
subprocess.run(['/usr/bin/codesign', '--verify', '--strict', str(app)], check=True)
app_info = plistlib.loads((app/'Contents/Info.plist').read_bytes())
if app_info['CFBundleShortVersionString'] != version: raise RuntimeError('Application version mismatch')
if hashlib.sha256((app/'Contents/Resources/Core/mihomo').read_bytes()).hexdigest() != CORE_SHA:
    raise RuntimeError('Official core digest mismatch')
audit_tree(app)

upstream = ROOT/'Research/mihomo-v1.19.33-source.tar.gz'
if not upstream.exists():
    request = urllib.request.Request('https://api.github.com/repos/MetaCubeX/mihomo/tarball/v1.19.33',
                                     headers={'User-Agent': 'AppProxy-build'})
    with urllib.request.urlopen(request, timeout=60) as response: data = response.read(20_000_001)
    if len(data) > 20_000_000 or hashlib.sha256(data).hexdigest() != SOURCE_SHA:
        raise RuntimeError('Official source archive digest mismatch')
    upstream.parent.mkdir(exist_ok=True)
    upstream.write_bytes(data)
if hashlib.sha256(upstream.read_bytes()).hexdigest() != SOURCE_SHA:
    raise RuntimeError('Official source archive digest mismatch')

output = ROOT/'dist'/('AppProxy-'+version+'-arm64.dmg')
if output.exists(): raise RuntimeError('Output DMG already exists; choose a new version instead of replacing it')
ROOT.joinpath('.build').mkdir(exist_ok=True)
with tempfile.TemporaryDirectory(prefix='dmg-stage-', dir=ROOT/'.build') as temporary:
    stage = pathlib.Path(temporary)/'AppProxy'
    stage.mkdir()
    subprocess.run(['/usr/bin/ditto', '--norsrc', '--noextattr', '--noqtn', str(app), str(stage/'AppProxy.app')], check=True)
    (stage/'Applications').symlink_to('/Applications')
    (stage/'安装说明.txt').write_text(
        '将 AppProxy.app 拖到 Applications 文件夹，再从“应用程序”打开。\n\n'
        '首次启动没有订阅或节点，只自动检测本机的 ChatGPT。\n'
        '请在“订阅与节点”自行导入 HTTPS 订阅或本地 YAML。\n'
        '完全退出 ChatGPT 后，点击“开启代理”。\n\n'
        '当前为开发签名版本，尚未经过 Apple 公证。\n'
        '许可证、源码与构建材料见 Source 文件夹。\n', encoding='utf-8')
    source = stage/'Source'
    source.mkdir()
    shutil.copyfile(ROOT/'docs/distribution/源码说明.md', source/'README.md')
    shutil.copyfile(upstream, source/'mihomo-v1.19.33-source.tar.gz')
    archive_path = source/('AppProxy-'+version+'-source.zip')
    skipped = {'.git', '.build', '__pycache__', '.swiftpm', 'xcuserdata'}
    with zipfile.ZipFile(archive_path, 'w', zipfile.ZIP_DEFLATED) as archive:
        files = [ROOT/name for name in ['Package.swift', 'LICENSE', 'THIRD_PARTY_NOTICES.md']]
        for name in ['Sources', 'Resources', 'Vendor/Yams', 'scripts', 'Tests', 'docs/distribution']:
            files += [path for path in (ROOT/name).rglob('*') if path.is_file()]
        for path in sorted(files):
            relative = path.relative_to(ROOT)
            if path.name == '.DS_Store' or any(part in skipped for part in relative.parts): continue
            if path.is_symlink(): raise RuntimeError('Unexpected source symlink')
            archive.write(path, pathlib.PurePosixPath('AppProxy-Source', *relative.parts))
        archive.write(ROOT/'docs/distribution/源码说明.md', 'AppProxy-Source/README.md')
    count = audit_tree(stage)
    subprocess.run(['/usr/bin/codesign', '--verify', '--strict', str(stage/'AppProxy.app')], check=True)
    subprocess.run(['/usr/sbin/diskutil', 'image', 'create', 'from', '--format', 'UDZO',
                    '--volumeName', 'AppProxy', str(stage), str(output)], check=True)

subprocess.run(['/usr/bin/hdiutil', 'verify', str(output)], check=True)
# Mount only this newly created image, read-only and without opening Finder.
with tempfile.TemporaryDirectory(prefix='dmg-check-', dir=ROOT/'.build') as temporary:
    mountpoint = pathlib.Path(temporary)/'volume'
    result = subprocess.run(['/usr/bin/hdiutil', 'attach', '-readonly', '-nobrowse', '-plist',
                             '-mountpoint', str(mountpoint), str(output)], check=True, capture_output=True)
    entities = plistlib.loads(result.stdout)['system-entities']
    device = entities[0]['dev-entry']
    try:
        mounted_count = audit_tree(mountpoint)
        assert (mountpoint/'Applications').is_symlink()
        subprocess.run(['/usr/bin/codesign', '--verify', '--strict', str(mountpoint/'AppProxy.app')], check=True)
        assert not (mountpoint/'AppProxy.app/Contents/Resources/Documentation/08-Codex配置排查.md').exists()
    finally:
        subprocess.run(['/usr/sbin/diskutil', 'eject', device], check=True)
assert profile_before == profile_snapshot(), 'Local personal profile changed unexpectedly'
report = {'version': version, 'format': 'UDZO', 'architecture': 'arm64',
          'defaultDiscovery': ['ChatGPT'], 'embeddedSubscription': False, 'embeddedNodes': False,
          'personalMarkersAbsent': True, 'localProfileUnchanged': True,
          'sourceMaterialsIncluded': True, 'mountedApplicationSignatureVerified': True,
          'filesAudited': mounted_count, 'sha256': hashlib.sha256(output.read_bytes()).hexdigest(),
          'signing': 'local development app signature; not notarized'}
(ROOT/'Research').mkdir(exist_ok=True)
(ROOT/'Research'/('dmg-verification-'+version+'.json')).write_text(json.dumps(report, indent=2)+'\n')
print(json.dumps(report, indent=2))
print('Created '+output.name)

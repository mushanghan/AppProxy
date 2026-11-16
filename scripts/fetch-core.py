#!/usr/bin/env python3
"""Pinned official release only; verify compressed and executable SHA256 before chmod."""
import gzip,hashlib,json,pathlib,urllib.request
root=pathlib.Path(__file__).resolve().parents[1]
version='v1.19.33';name=f'mihomo-darwin-arm64-{version}.gz'
archive_hash='060b64b0f2c9a310831db0fe4adb2878de67bfa606c311813c1f13966aa504b6'
exe_hash='f3e8ae41397c08cbf900ce1f7c8a168285d29954e9bca5d84d69a2b2561adfe9'
core=root/'Research/bin/mihomo';archive=root/'Research/mihomo.gz'
if core.exists() and hashlib.sha256(core.read_bytes()).hexdigest()==exe_hash:
 print('Official pinned core already verified.');raise SystemExit(0)
if not archive.exists() or hashlib.sha256(archive.read_bytes()).hexdigest()!=archive_hash:
 request=urllib.request.Request(f'https://github.com/MetaCubeX/mihomo/releases/download/{version}/{name}',headers={'User-Agent':'AppProxy-build'})
 with urllib.request.urlopen(request,timeout=60) as response:
  data=response.read(100_000_001)
 if len(data)>100_000_000 or hashlib.sha256(data).hexdigest()!=archive_hash:raise SystemExit('Official archive digest mismatch; nothing installed.')
 archive.parent.mkdir(exist_ok=True);archive.write_bytes(data)
with gzip.open(archive,'rb') as stream:binary=stream.read(150_000_001)
if len(binary)>150_000_000 or hashlib.sha256(binary).hexdigest()!=exe_hash:raise SystemExit('Executable digest mismatch; nothing installed.')
core.parent.mkdir(exist_ok=True);temp=core.with_suffix('.pending');temp.write_bytes(binary);temp.chmod(0o755);temp.replace(core)
print('Downloaded and verified official Mihomo',version)

"""Real official-core/local-fixture lifecycle test. Never changes macOS network settings."""
import json
import os
import pathlib
import secrets
import shutil
import signal
import socket
import subprocess
import tempfile
import time
import urllib.request
import uuid

root = pathlib.Path(__file__).resolve().parents[2]
directory = pathlib.Path(tempfile.gettempdir()) / ('AppProxy-' + str(uuid.uuid4()))
directory.mkdir(mode=0o700)
fixture_dir = pathlib.Path(tempfile.mkdtemp(prefix='appproxy-lifecycle-fixture-')).resolve()
children = []
opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
report = {'scope': __doc__, 'checks': {}}

def wait_until(predicate, seconds=8):
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        try:
            if predicate(): return
        except (OSError, ValueError): pass
        time.sleep(.1)
    raise AssertionError('Bounded lifecycle expectation timed out')

def private_write(path, value):
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    with os.fdopen(fd, 'w') as file: json.dump(value, file)

def free_port():
    with socket.socket() as listener:
        listener.bind(('127.0.0.1', 0))
        return listener.getsockname()[1]

secret = secrets.token_hex(32)
api_port, mixed = free_port(), free_port()
while mixed == api_port: mixed = free_port()

def api(path):
    request = urllib.request.Request(f'http://127.0.0.1:{api_port}{path}',
        headers={'Authorization': 'Bearer ' + secret})
    with opener.open(request, timeout=.5) as response: return json.load(response)

try:
    before = json.loads(subprocess.check_output(['/usr/bin/swift', str(root/'Tests/Integration/ProxySnapshot.swift')]))
    ports_file = fixture_dir/'ports.json'
    fixture = subprocess.Popen(['/usr/bin/python3', str(root/'Tests/Integration/http_proxy_fixture.py'), str(ports_file)],
        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    children.append(fixture)
    wait_until(ports_file.exists)
    ports = json.loads(ports_file.read_text())
    # A unique compiled fixture stands for a test target. No user application is touched.
    target_path = fixture_dir/'unique-target'
    source = fixture_dir/'target.c'
    source.write_text('#include <unistd.h>\nint main(void) { sleep(60); return 0; }\n')
    subprocess.run(['/usr/bin/xcrun', 'clang', str(source), '-o', str(target_path)], check=True)
    target = subprocess.Popen([str(target_path)])
    children.append(target)
    time.sleep(.1)
    assert target.poll() is None
    private_write(directory/'application-launch.json', {'executablePaths': [str(target_path)],
        'supervisorPID': 0, 'supervisorStart': 0, 'supervisorPath': ''})
    config = {'mode': 'rule', 'log-level': 'warning', 'allow-lan': False,
        'bind-address': '127.0.0.1', 'mixed-port': mixed, 'port': 0, 'socks-port': 0,
        'redir-port': 0, 'tproxy-port': 0, 'external-controller': f'127.0.0.1:{api_port}',
        'secret': secret, 'find-process-mode': 'off', 'tun': {'enable': False},
        'dns': {'enable': False}, 'ipv6': True,
        'proxies': [{'name': 'LOCAL-ONLY-UPSTREAM', 'type': 'http', 'server': '127.0.0.1', 'port': ports['proxy']}],
        'proxy-groups': [{'name': 'APP-PROXY', 'type': 'select', 'proxies': ['LOCAL-ONLY-UPSTREAM']}],
        'rules': ['MATCH,APP-PROXY', 'MATCH,REJECT']}
    private_write(directory/'config.json', config)
    # Only this disposable wrapper is killed in the parent-crash check.
    wrapper = subprocess.Popen(['/usr/bin/python3', '-c',
        'import subprocess,sys,time; p=subprocess.Popen(sys.argv[1:]); print(p.pid,flush=True); time.sleep(60)',
        str(root/'.build/debug/AppProxySupervisor'), str(root/'Research/bin/mihomo'),
        str(directory), '--application-listener'], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
    children.append(wrapper)
    supervisor_pid = int(wrapper.stdout.readline())
    wait_until(lambda: api('/version')['version'] == 'v1.19.33')
    wait_until(lambda: (directory/'owned-core.json').exists())
    time.sleep(.6)  # Let the supervisor observe the test target before simulating a crash.
    wrapper.terminate()
    wrapper.wait(timeout=3)
    time.sleep(.7)
    assert api('/version')['version'] == 'v1.19.33'
    report['checks']['listenerSurvivesParentExit'] = True
    # SIGTERM is deferred while the target needs the listener.
    os.kill(supervisor_pid, signal.SIGTERM)
    time.sleep(.7)
    assert api('/version')['version'] == 'v1.19.33'
    report['checks']['stopDeferredWhileTargetRuns'] = True
    curl = subprocess.Popen(['/usr/bin/curl', '--silent', '--fail', '--noproxy', '', '--max-time', '5',
        '--proxy', f'http://127.0.0.1:{mixed}', f'http://127.0.0.1:{ports["destination"]}/fixture'], stdout=subprocess.PIPE)
    children.append(curl)
    observations = []
    wait_until(lambda: observations.extend(api('/connections').get('connections') or []) or bool(observations))
    output = curl.communicate(timeout=6)[0]
    assert curl.returncode == 0 and output == b'local-proxy-fixture'
    evidence = observations[0]
    assert evidence['rule'] == 'Match' and 'APP-PROXY' in evidence['chains'] and 'DIRECT' not in evidence['chains']
    report['checks']['localRequestUsesPrivateOutboundWithoutProcessLookup'] = True
    report['connection'] = {key: evidence[key] for key in ['rule', 'chains']}
    old_core = json.loads((directory/'owned-core.json').read_text())['pid']
    os.kill(old_core, signal.SIGKILL)
    wait_until(lambda: json.loads((directory/'owned-core.json').read_text())['pid'] != old_core)
    wait_until(lambda: api('/version')['version'] == 'v1.19.33')
    report['checks']['coreCrashRestartsSamePrivatePort'] = True
    target.terminate()
    target.wait(timeout=3)
    wait_until(lambda: not directory.exists())
    report['checks']['targetExitCleansPrivateRuntime'] = True
    after = json.loads(subprocess.check_output(['/usr/bin/swift', str(root/'Tests/Integration/ProxySnapshot.swift')]))
    assert before == after
    report['checks']['systemProxyDigestsUnchanged'] = True
finally:
    for child in reversed(children):
        if child.poll() is None:
            child.terminate()
            try: child.wait(timeout=3)
            except subprocess.TimeoutExpired: child.kill(); child.wait()
    if 'supervisor_pid' in globals():
        try: os.kill(supervisor_pid, signal.SIGTERM)
        except ProcessLookupError: pass
    shutil.rmtree(fixture_dir, ignore_errors=True)
    # A failed test retains its runtime for ownership-safe inspection instead of deleting a live config.
    (root/'Research/dedicated-listener-lifecycle.json').write_text(json.dumps(report, indent=2)+'\n')
print(json.dumps(report, indent=2))

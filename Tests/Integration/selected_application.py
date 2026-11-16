"""Actual signed app worker, production rules, loopback-only upstream proof.

This is a controlled worker request, NOT a desktop ChatGPT login test or remote node.
No system proxy changes, credentials, TUN, DNS changes or Clash access.
"""
import argparse
import json
import pathlib
import secrets
import shutil
import socket
import subprocess
import tempfile
import time
import urllib.request

parser = argparse.ArgumentParser()
parser.add_argument('--cli', required=True)
parser.add_argument('--core', required=True)
parser.add_argument('--app', required=True)
parser.add_argument('--output', required=True)
args = parser.parse_args()
core = pathlib.Path(args.core).resolve()
preview = json.loads(subprocess.check_output([args.cli, 'preview-app-rules', args.app, str(core)], text=True))
node = next(path for path in preview['application']['executablePaths'] if pathlib.Path(path).name == 'node')
report = {'scope': __doc__.strip(), 'worker': node, 'productionRuleCount': len(preview['rules']), 'trials': []}
opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))

def port():
    with socket.socket() as listener:
        listener.bind(('127.0.0.1', 0))
        return listener.getsockname()[1]

with tempfile.TemporaryDirectory(prefix='appproxy-selected-app-') as temporary:
    directory = pathlib.Path(temporary)
    directory.chmod(0o700)
    ports_file = directory / 'ports.json'
    fixture = subprocess.Popen(['/usr/bin/python3', str(pathlib.Path(__file__).with_name('http_proxy_fixture.py')), str(ports_file)],
                               stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    try:
        for _ in range(80):
            if ports_file.exists(): break
            time.sleep(.05)
        ports = json.loads(ports_file.read_text())
        for label, binary, process_mode, expected_proxy in [('selected_signed_worker', node, 'always', True),
                ('unselected_application', '/usr/bin/curl', 'always', False),
                ('unknown_source', node, 'off', False)]:
            api, mixed = port(), port()
            while mixed == api: mixed = port()
            secret = secrets.token_hex(32)
            config = {'mode': 'rule', 'mixed-port': mixed, 'bind-address': '127.0.0.1', 'allow-lan': False,
                      'external-controller': f'127.0.0.1:{api}', 'secret': secret, 'find-process-mode': process_mode,
                      'tun': {'enable': False}, 'dns': {'enable': False}, 'log-level': 'debug',
                      'proxies': [{'name': 'LOOPBACK-ONLY-UPSTREAM', 'type': 'http', 'server': '127.0.0.1', 'port': ports['proxy']}],
                      'proxy-groups': [{'name': 'APP-PROXY', 'type': 'select', 'proxies': ['LOOPBACK-ONLY-UPSTREAM']}],
                      'rules': preview['rules']}
            file = directory / 'config.json'
            file.write_text(json.dumps(config))
            file.chmod(0o600)
            environment = {'HOME': str(directory), 'PATH': '/usr/bin:/bin', 'LANG': 'en_US.UTF-8'}
            log_path = directory / 'core.log'
            log_path.touch(mode=0o600, exist_ok=True)
            log = log_path.open('w')
            child = subprocess.Popen([str(core), '-d', str(directory), '-f', str(file)], env=environment,
                                     stdout=log, stderr=log)
            try:
                def get(path):
                    request = urllib.request.Request(f'http://127.0.0.1:{api}'+path, headers={'Authorization': 'Bearer '+secret})
                    with opener.open(request, timeout=2) as response: return json.load(response)
                ready = False
                for _ in range(80):
                    try:
                        if get('/version')['version'] == 'v1.19.33':
                            with socket.create_connection(('127.0.0.1', mixed), timeout=.2):
                                ready = True
                            break
                    except Exception: pass
                    time.sleep(.05)
                assert ready, 'Controller and proxy listener must both be ready'
                before = json.loads(ports_file.read_text())['connects']
                target = f'http://127.0.0.1:{ports["destination"]}/fixture'
                if binary == '/usr/bin/curl':
                    command = [binary, '-q', '--silent', '--fail', '--noproxy', '', '--max-time', '4',
                               '--proxy', f'http://127.0.0.1:{mixed}', target]
                else:
                    script = """const http=require('node:http');
const target=new URL(process.argv[2]);
const req=http.get({host:'127.0.0.1',port:Number(process.argv[1]),path:target.href,headers:{Host:target.host},agent:false},r=>{
 let body='';r.on('data',d=>body+=d);r.on('end',()=>{process.stdout.write(body);process.exit(r.statusCode===200?0:2)});
});req.setTimeout(4000,()=>req.destroy());req.on('error',e=>{console.error(e.code||'REQUEST_FAILED');process.exit(3)});"""
                    command = [binary, '-e', script, str(mixed), target]
                client = subprocess.Popen(command, env=environment, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
                evidence = []
                deadline = time.monotonic()+6
                while client.poll() is None and time.monotonic()<deadline:
                    for connection in get('/connections').get('connections') or []:
                        metadata = connection.get('metadata') or {}
                        if metadata.get('destinationPort') == str(ports['destination']):
                            item = {'processPath': metadata.get('processPath'), 'rule': connection.get('rule'), 'chains': connection.get('chains')}
                            if item not in evidence: evidence.append(item)
                    time.sleep(.025)
                out, error = client.communicate(timeout=2)
                after = json.loads(ports_file.read_text())['connects']
                through_proxy = any('APP-PROXY' in item['chains'] for item in evidence)
                passed = (client.returncode == 0 and out == 'local-proxy-fixture' and bool(evidence)
                          and after-before == int(expected_proxy) and through_proxy == expected_proxy)
                if expected_proxy:
                    passed = passed and any(item['processPath'] == node and item['rule'] == 'ProcessPathRegex' for item in evidence)
                else:
                    passed = passed and all(item['chains'] == ['DIRECT'] for item in evidence)
                trial = {'scenario': label, 'passed': passed, 'clientExit': client.returncode,
                         'upstreamConnections': after-before, 'evidence': evidence}
                if binary != '/usr/bin/curl' and error.strip(): trial['clientErrorCode'] = error.strip()[:80]
                if not passed:
                    trial['controlledCoreLog'] = log_path.read_text().replace(secret, '[REDACTED]')[-6000:]
                report['trials'].append(trial)
                print(json.dumps(trial, ensure_ascii=False), flush=True)
            finally:
                child.terminate()
                try: child.wait(timeout=3)
                except subprocess.TimeoutExpired: child.kill(); child.wait(timeout=3)
                log.close()
    finally:
        fixture.terminate()
        try: fixture.wait(timeout=3)
        except subprocess.TimeoutExpired: fixture.kill(); fixture.wait(timeout=3)

pathlib.Path(args.output).write_text(json.dumps(report, ensure_ascii=False, indent=2)+'\n')
raise SystemExit(0 if all(trial['passed'] for trial in report['trials']) else 1)

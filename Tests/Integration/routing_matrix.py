#!/usr/bin/env python3
"""Integration tests with official Mihomo and local-only fixtures. NEVER enables TUN."""
import argparse, contextlib, hashlib, http.server, json, pathlib, secrets, shutil, socket, subprocess, tempfile, threading, time, urllib.request
ap=argparse.ArgumentParser();ap.add_argument('--core',required=True);ap.add_argument('--output',required=True);args=ap.parse_args()
core=pathlib.Path(args.core).resolve()
assert hashlib.sha256(core.read_bytes()).hexdigest()=='f3e8ae41397c08cbf900ce1f7c8a168285d29954e9bca5d84d69a2b2561adfe9'
def port():
 with socket.socket() as s:s.bind(('127.0.0.1',0));return s.getsockname()[1]
class Handler(http.server.BaseHTTPRequestHandler):
 def do_GET(self):
  time.sleep(.8);self.send_response(200);self.end_headers()
  with contextlib.suppress(BrokenPipeError): self.wfile.write(b'local-fixture')
 def log_message(self,*args):pass
class IPv6Server(http.server.ThreadingHTTPServer): address_family=socket.AF_INET6
servers=[http.server.ThreadingHTTPServer(('127.0.0.1',0),Handler)]
try:servers.append(IPv6Server(('::1',0),Handler))
except OSError:pass
for server in servers:threading.Thread(target=server.serve_forever,daemon=True).start()
results=[]
with tempfile.TemporaryDirectory(prefix='appproxy-matrix-') as tmp:
 copy=pathlib.Path(tmp)/'curl';subprocess.run(['/usr/bin/xcrun','clang',str(pathlib.Path(__file__).with_name('loopback_client.c')),'-lcurl','-o',str(copy)],check=True)
 scenarios=[
  ('process_path',['PROCESS-PATH,/usr/bin/curl,PROCESS-PROBE','MATCH,DIRECT'],'/usr/bin/curl','ProcessPath',True),
  ('process_name',['PROCESS-NAME,curl,PROCESS-PROBE','MATCH,DIRECT'],'/usr/bin/curl','ProcessName',True),
  ('exact_path_regex',[r'PROCESS-PATH-REGEX,(?-i)\A/usr/bin/curl\z,PROCESS-PROBE','MATCH,DIRECT'],'/usr/bin/curl','ProcessPathRegex',True),
  ('case_sensitive_isolation',[r'PROCESS-PATH-REGEX,(?-i)\A/usr/bin/CURL\z,PROCESS-PROBE','MATCH,DIRECT'],'/usr/bin/curl','Match',False),
  ('same_name_other_path',[r'PROCESS-PATH-REGEX,(?-i)\A/usr/bin/curl\z,PROCESS-PROBE','MATCH,DIRECT'],str(copy),'Match',False),
  ('unselected_direct',['PROCESS-PATH,/no/such/executable,PROCESS-PROBE','MATCH,DIRECT'],'/usr/bin/curl','Match',False),
  ('unknown_reject',['PROCESS-PATH-REGEX,^$,REJECT','MATCH,DIRECT'],'/usr/bin/curl','ProcessPathRegex',False),
 ]
 if len(servers)>1:scenarios.append(('ipv6_loopback_destination',['MATCH,DIRECT'],'/usr/bin/curl','Match',False))
 for name,rules,binary,expected,selected in scenarios:
  directory=pathlib.Path(tmp)/name;directory.mkdir(mode=0o700)
  mixed,api=port(),port();secret=secrets.token_hex(32)
  config={'mixed-port':mixed,'bind-address':'127.0.0.1','allow-lan':False,'external-controller':f'127.0.0.1:{api}','secret':secret,'find-process-mode':'off' if name=='unknown_reject' else 'always','mode':'rule','log-level':'debug','tun':{'enable':False},'dns':{'enable':False},'proxy-groups':[{'name':'PROCESS-PROBE','type':'select','proxies':['DIRECT']}],'rules':rules}
  conf=directory/'config.json';conf.write_text(json.dumps(config));conf.chmod(0o600)
  opener=urllib.request.build_opener(urllib.request.ProxyHandler({}))
  def get(path,auth=True):
   req=urllib.request.Request(f'http://127.0.0.1:{api}{path}',headers={'Authorization':f'Bearer {secret}'} if auth else {})
   return opener.open(req,timeout=1)
  with (directory/'core.log').open('w+') as log:
   proc=subprocess.Popen([str(core),'-d',str(directory),'-f',str(conf)],stdout=log,stderr=log)
   try:
    for _ in range(60):
     try:version=json.load(get('/version'));break
     except Exception:time.sleep(.05)
    else:raise RuntimeError('core failed to start')
    server=servers[-1] if name=='ipv6_loopback_destination' else servers[0]
    target=f'http://[::1]:{server.server_port}/probe' if name=='ipv6_loopback_destination' else f'http://127.0.0.1:{server.server_port}/probe'
    client=subprocess.Popen([binary,'--silent','--show-error','--fail','--noproxy','','--max-time','5','--proxy',f'http://127.0.0.1:{mixed}',target],stdout=subprocess.PIPE,stderr=subprocess.PIPE)
    connections=[];deadline=time.monotonic()+4
    while time.monotonic()<deadline:
     connections=json.load(get('/connections')).get('connections') or []
     if connections or client.poll() is not None:break
     time.sleep(.05)
    out,err=client.communicate(timeout=6)
    evidence=[{'process':c['metadata'].get('process'),'processPath':c['metadata'].get('processPath'),'network':c['metadata'].get('network'),'rule':c.get('rule'),'chains':c.get('chains')} for c in connections]
   finally:
    proc.terminate()
    try:proc.wait(timeout=5)
    except subprocess.TimeoutExpired:proc.kill();proc.wait()
   log.seek(0);logs=log.read().replace(secret,'[REDACTED]')
   if name=='unknown_reject':passed=client.returncode!=0 and 'ProcessPathRegex' in logs and 'using REJECT' in logs
   else:passed=client.returncode==0 and out==b'local-fixture' and len(evidence)==1 and evidence[0]['rule']==expected and (('PROCESS-PROBE' in evidence[0]['chains'])==selected) and evidence[0]['chains'][0]=='DIRECT'
   results.append({'scenario':name,'passed':passed,'client_exit':client.returncode,'evidence':evidence,'logs':logs})
for server in servers:server.shutdown()
pathlib.Path(args.output).write_text(json.dumps({'scope':'Loopback TCP only. No remote proxy, no TUN, no system DNS changes. IPv6 test is outbound loopback only.','results':results},indent=2))
for result in results:print(result['scenario'], 'PASS' if result['passed'] else 'FAIL',result['evidence'])
raise SystemExit(0 if all(x['passed'] for x in results) else 1)

#!/usr/bin/env python3
"""Official core + loopback TCP only. Does not alter proxy, routes, DNS or TUN."""
import argparse, hashlib, http.server, json, os, pathlib, secrets, socket, subprocess, tempfile, threading, time, urllib.request
p=argparse.ArgumentParser(); p.add_argument('--core',required=True); p.add_argument('--output',required=True); a=p.parse_args()
core=pathlib.Path(a.core).resolve()
def freeport():
 with socket.socket() as s: s.bind(('127.0.0.1',0)); return s.getsockname()[1]
class Handler(http.server.BaseHTTPRequestHandler):
 def do_GET(self):
  time.sleep(2); self.send_response(200); self.end_headers(); self.wfile.write(b'AppProxy loopback fixture\n')
 def log_message(self,*args): pass
server=http.server.ThreadingHTTPServer(('127.0.0.1',0),Handler)
threading.Thread(target=server.serve_forever,daemon=True).start()
result={'scope':'loopback-only; no TUN; no system changes','core_sha256':hashlib.sha256(core.read_bytes()).hexdigest(),'trials':[]}
try:
 with tempfile.TemporaryDirectory(prefix='appproxy-probe-') as tmp:
  mixed,api=freeport(),freeport(); secret=secrets.token_hex(32)
  config={'mixed-port':mixed,'bind-address':'127.0.0.1','allow-lan':False,'external-controller':f'127.0.0.1:{api}','secret':secret,'find-process-mode':'always','mode':'rule','log-level':'debug','tun':{'enable':False},'dns':{'enable':False},'proxy-groups':[{'name':'PROCESS-PROBE','type':'select','proxies':['DIRECT']}],'rules':['PROCESS-PATH,/usr/bin/curl,PROCESS-PROBE','PROCESS-NAME,curl,PROCESS-PROBE','MATCH,DIRECT']}
  conf=pathlib.Path(tmp)/'config.json'; conf.write_text(json.dumps(config)); conf.chmod(0o600)
  with open(pathlib.Path(tmp)/'core.log','w+') as log:
   process=subprocess.Popen([str(core),'-d',tmp,'-f',str(conf)],stdout=log,stderr=log)
   opener=urllib.request.build_opener(urllib.request.ProxyHandler({}))
   def get(path,auth=True):
    req=urllib.request.Request(f'http://127.0.0.1:{api}{path}',headers={'Authorization':f'Bearer {secret}'} if auth else {})
    return opener.open(req,timeout=2)
   try:
    for _ in range(50):
     try: result['version']=json.load(get('/version')); break
     except Exception: time.sleep(.1)
    else: raise RuntimeError('core not ready')
    try: get('/version',False); result['unauthorized_status']=200
    except urllib.error.HTTPError as e: result['unauthorized_status']=e.code
    for n in range(3):
     client=subprocess.Popen(['/usr/bin/curl','--silent','--show-error','--noproxy','','--max-time','5','--proxy',f'http://127.0.0.1:{mixed}',f'http://127.0.0.1:{server.server_port}/probe'],stdout=subprocess.PIPE,stderr=subprocess.PIPE)
     time.sleep(.4); connections=json.load(get('/connections'))
     out,err=client.communicate(timeout=8)
     result['trials'].append({'client':'/usr/bin/curl','exit':client.returncode,'response':out.decode().strip(),'connections':connections.get('connections') or []})
   finally:
    process.terminate()
    try: process.wait(timeout=5)
    except subprocess.TimeoutExpired: process.kill(); process.wait()
    log.seek(0); result['logs']=log.read().replace(secret,'[REDACTED]')
finally: server.shutdown()
pathlib.Path(a.output).write_text(json.dumps(result,indent=2,ensure_ascii=False))
print(json.dumps({'version':result.get('version'),'unauthorized_status':result.get('unauthorized_status'),'trials':[{'exit':t['exit'],'connections':[{'process':c['metadata'].get('process'),'processPath':c['metadata'].get('processPath'),'rule':c.get('rule'),'chains':c.get('chains')} for c in t['connections']]} for t in result['trials']]},indent=2))

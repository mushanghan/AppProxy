#!/usr/bin/env python3
"""Local SOCKS UDP fixtures, never TUN or system DNS changes."""
import argparse,contextlib,http.client,json,os,pathlib,secrets,socket,struct,subprocess,tempfile,threading,time
p=argparse.ArgumentParser();p.add_argument('--core',required=True);p.add_argument('--output',required=True);a=p.parse_args()
core=pathlib.Path(a.core).resolve()
def port():
 with socket.socket() as s:s.bind(('127.0.0.1',0));return s.getsockname()[1]
def recv(s,n):
 b=b''
 while len(b)<n:
  chunk=s.recv(n-len(b))
  if not chunk:raise RuntimeError('SOCKS control closed')
  b+=chunk
 return b
source=subprocess.check_output(['/bin/ps','-p',str(os.getpid()),'-o','comm='],text=True).strip()
echo=socket.socket(socket.AF_INET,socket.SOCK_DGRAM);echo.bind(('127.0.0.1',0));echo.settimeout(.3)
stop=False
def serve():
 while not stop:
  try:data,address=echo.recvfrom(4096);echo.sendto(data,address)
  except socket.timeout:pass
threading.Thread(target=serve,daemon=True).start()
results=[]
try:
 for guarded in [False,True]:
  with tempfile.TemporaryDirectory(prefix='appproxy-udp-') as tmp:
   mixed,api=port(),port();secret=secrets.token_hex(32)
   rules=[f'PROCESS-PATH,{source},NO-UDP',f'PROCESS-PATH,{source},REJECT','MATCH,DIRECT'] if guarded else ['MATCH,DIRECT']
   cfg={'mixed-port':mixed,'bind-address':'127.0.0.1','allow-lan':False,'external-controller':f'127.0.0.1:{api}','secret':secret,'find-process-mode':'always','log-level':'debug','mode':'rule','tun':{'enable':False},'dns':{'enable':False},'proxies':[{'name':'NO-UDP','type':'socks5','server':'127.0.0.1','port':port(),'udp':False}],'rules':rules}
   file=pathlib.Path(tmp)/'config.json';file.write_text(json.dumps(cfg));file.chmod(0o600)
   with (pathlib.Path(tmp)/'log').open('w+') as log:
    proc=subprocess.Popen([str(core),'-d',tmp,'-f',str(file)],stdout=log,stderr=log)
    try:
     for _ in range(60):
      try:
       c=http.client.HTTPConnection('127.0.0.1',api,timeout=1);c.request('GET','/version',headers={'Authorization':'Bearer '+secret});r=c.getresponse();r.read();c.close()
       if r.status==200:break
      except OSError:pass
      time.sleep(.05)
     with socket.create_connection(('127.0.0.1',mixed),timeout=2) as control:
      control.sendall(b'\x05\x01\x00');assert recv(control,2)==b'\x05\x00'
      control.sendall(b'\x05\x03\x00\x01'+b'\0'*6);reply=recv(control,4);assert reply[1]==0
      if reply[3]==1:host=socket.inet_ntoa(recv(control,4))
      elif reply[3]==4:host=socket.inet_ntop(socket.AF_INET6,recv(control,16))
      else:raise RuntimeError('unexpected SOCKS address')
      target_port=struct.unpack('!H',recv(control,2))[0]
      with socket.socket(socket.AF_INET,socket.SOCK_DGRAM) as udp:
       udp.bind(('127.0.0.1',0));udp.settimeout(1.5)
       payload=b'AppProxy-local-UDP-evidence';packet=b'\0\0\0\1'+socket.inet_aton('127.0.0.1')+struct.pack('!H',echo.getsockname()[1])+payload
       udp.sendto(packet,('127.0.0.1',target_port))
       try:response=udp.recv(4096);received=response.endswith(payload)
       except socket.timeout:received=False
    finally:
     proc.terminate()
     try:proc.wait(timeout=5)
     except subprocess.TimeoutExpired:proc.kill();proc.wait()
    log.seek(0);logs=log.read().replace(secret,'[REDACTED]')
    passed=(not received and 'using REJECT' in logs and 'ProcessPath' in logs) if guarded else (received and 'using DIRECT' in logs)
    results.append({'scenario':'selected_no_udp_rejects' if guarded else 'unselected_udp_direct','passed':passed,'echo_received':received,'source_process':source,'logs':logs})
finally:stop=True;echo.close()
pathlib.Path(a.output).write_text(json.dumps({'scope':'Local UDP via SOCKS association only; not TUN/QUIC/DNS acceptance','results':results},indent=2))
print(json.dumps([{k:v for k,v in x.items() if k!='logs'} for x in results],indent=2))
raise SystemExit(0 if all(x['passed'] for x in results) else 1)

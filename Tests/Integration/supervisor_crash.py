#!/usr/bin/env python3
"""Kills ONLY the diagnostic parent created here, checks owned core cleanup."""
import argparse,json,os,pathlib,select,signal,subprocess,time
p=argparse.ArgumentParser();p.add_argument('--cli',required=True);p.add_argument('--core',required=True);p.add_argument('--output',required=True);a=p.parse_args()
def children(pid):
 result=subprocess.run(['/usr/bin/pgrep','-P',str(pid)],capture_output=True,text=True)
 return [int(x) for x in result.stdout.split()]
def alive(pid):
 result=subprocess.run(['/bin/ps','-p',str(pid),'-o','stat='],capture_output=True,text=True)
 return result.returncode==0 and 'Z' not in result.stdout
parent=subprocess.Popen([str(pathlib.Path(a.cli).resolve()),'hold',str(pathlib.Path(a.core).resolve())],stdout=subprocess.PIPE,stderr=subprocess.PIPE,text=True)
owned=[];result={}
try:
 deadline=time.monotonic()+20
 while time.monotonic()<deadline:
  if select.select([parent.stdout],[],[],.2)[0]:
   line=os.read(parent.stdout.fileno(),4096).decode()
   if 'READY' in line:break
  if parent.poll() is not None:raise RuntimeError('diagnostic parent failed')
 else:raise RuntimeError('startup timed out')
 supervisors=children(parent.pid);assert len(supervisors)==1
 cores=children(supervisors[0]);assert len(cores)==1
 owned=supervisors+cores
 command=subprocess.check_output(['/bin/ps','-p',str(cores[0]),'-o','command='],text=True)
 # Generated temporary directory contains no spaces; no credentials are in argv.
 directory=command.split(' -d ',1)[1].split(' -f ',1)[0]
 parent.kill();parent.wait(timeout=3)
 deadline=time.monotonic()+12
 while time.monotonic()<deadline and any(alive(pid) for pid in owned):time.sleep(.2)
 result={'scope':'unprivileged diagnostic mode only; no TUN','parent_sigkill':True,'supervisor_exited':not alive(supervisors[0]),'core_exited':not alive(cores[0]),'private_runtime_removed':not pathlib.Path(directory).exists()}
 assert all(result[k] for k in ['supervisor_exited','core_exited','private_runtime_removed'])
finally:
 if parent.poll() is None:parent.terminate();parent.wait(timeout=10)
 for pid in owned:
  if alive(pid):os.kill(pid,signal.SIGTERM)
 pathlib.Path(a.output).write_text(json.dumps(result,indent=2))
print(json.dumps(result,indent=2))

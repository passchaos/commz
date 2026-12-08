import argparse,subprocess,sys,time,json,hashlib
from pathlib import Path
p=argparse.ArgumentParser()
p.add_argument('--cwd',required=True)
p.add_argument('--log',required=True)
p.add_argument('command',nargs=argparse.REMAINDER)
a=p.parse_args()
cmd=a.command[1:] if a.command and a.command[0]=='--' else a.command
log=Path(a.log).resolve();log.parent.mkdir(parents=True,exist_ok=True)
start=time.time()
with log.open('wb') as out:
    run=subprocess.run(cmd,cwd=a.cwd,stdout=out,stderr=subprocess.STDOUT)
output=log.read_text(errors='replace')
metadata={'command':cmd,'cwd':str(Path(a.cwd).resolve()),'exit':run.returncode,'elapsed_s':time.time()-start,'log_sha256':hashlib.sha256(log.read_bytes()).hexdigest()}
log.with_suffix(log.suffix+'.json').write_text(json.dumps(metadata,indent=2)+'\n')
print(output[-14000:]);print(json.dumps(metadata))
sys.exit(run.returncode)

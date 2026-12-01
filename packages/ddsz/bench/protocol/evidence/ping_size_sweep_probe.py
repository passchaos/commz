import json,os,pathlib,selectors,signal,subprocess,statistics,time
prog=pathlib.Path('/nav_env/project-z/ddsz/zig-out/bin/ddsz-protocol-bench')
def wait_ready(p,timeout):
    sel=selectors.DefaultSelector();sel.register(p.stdout,selectors.EVENT_READ);deadline=time.monotonic()+timeout
    try:
        while time.monotonic()<deadline:
            if not sel.select(max(0,deadline-time.monotonic())):break
            line=p.stdout.readline()
            if not line:break
            if '"ready":true' in line:return True
    finally:sel.close()
    return False
def run(domain,payload,count,reliable,timeout=60):
    e={**os.environ,'DDSZ_BENCH_HOLD_PONG':'1'}
    rx=subprocess.Popen(['taskset','-c','13',str(prog),'pong',str(domain),str(count),str(payload),str(int(reliable)),'0',str(timeout)],stdout=subprocess.PIPE,stderr=subprocess.STDOUT,text=True,bufsize=1,stdin=subprocess.PIPE,start_new_session=True,env=e)
    if not wait_ready(rx,timeout):rx.kill();rx.communicate();return None
    tx=subprocess.run(['taskset','-c','12',str(prog),'ping',str(domain),str(count),str(payload),str(int(reliable)),'0',str(timeout)],stdout=subprocess.PIPE,stderr=subprocess.STDOUT,text=True,timeout=timeout*2)
    try:rx.communicate(input='',timeout=timeout)
    except subprocess.TimeoutExpired:
        try:os.killpg(os.getpgid(rx.pid),signal.SIGKILL)
        except OSError:pass
        rx.communicate()
    for line in tx.stdout.splitlines():
        try:j=json.loads(line)
        except ValueError:continue
        if j.get('role')=='ping' and not j.get('ready'):return j['p50_ns']/1000
    return None
out=[]
for reliable in (False,True):
    for payload in (1024,8192,32000,32744,65536):
        domain=175+int(reliable)
        v=[run(domain,payload,100,reliable) for _ in range(2)]
        out.append({'reliable':reliable,'payload':payload,'p50_us':v})
        print('rel',reliable,'payload',payload,'p50_us',[round(x,1) if x else None for x in v],flush=True)
pathlib.Path('/tmp/size_sweep.json').write_text(json.dumps(out,indent=2)+'\n')

import json,os,pathlib,selectors,signal,subprocess,time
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
def run(domain,payload,count,keep_last,timeout=60):
    e={**os.environ,'DDSZ_BENCH_HOLD_PONG':'1'}
    if keep_last:e['DDSZ_BENCH_KEEP_LAST']='1'
    rx=subprocess.Popen(['taskset','-c','13',str(prog),'pong',str(domain),str(count),str(payload),'1','0',str(timeout)],stdout=subprocess.PIPE,stderr=subprocess.STDOUT,text=True,bufsize=1,stdin=subprocess.PIPE,start_new_session=True,env=e)
    if not wait_ready(rx,timeout):rx.kill();rx.communicate();return None
    tx=subprocess.run(['taskset','-c','12',str(prog),'ping',str(domain),str(count),str(payload),'1','0',str(timeout)],stdout=subprocess.PIPE,stderr=subprocess.STDOUT,text=True,timeout=timeout*2,env=e)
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
for payload in (65536,32744):
    for keep_last in (False,True):
        v=[run(185+int(keep_last),payload,100,keep_last) for _ in range(2)]
        print('payload',payload,'keep_last',keep_last,'p50_us',[round(x,1) if x else None for x in v],flush=True)

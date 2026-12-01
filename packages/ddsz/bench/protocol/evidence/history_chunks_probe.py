import json,os,pathlib,selectors,signal,subprocess,time
# Compares the three engines on the fragmented 64 KiB reliable ping and
# records peak RSS, then sweeps ddsz payload sizes for KEEP_ALL history.
root=pathlib.Path('/nav_env/project-z/ddsz')
engines={
    'ddsz':root/'zig-out/bin/ddsz-protocol-bench',
    'fastdds':pathlib.Path('/tmp/ddsz-protocol-bench/fastdds-protocol'),
    'cyclone':pathlib.Path('/tmp/ddsz-protocol-bench/cyclone-protocol'),
}
def rss_kb(pid):
    try:
        for line in open(f'/proc/{pid}/status'):
            if line.startswith('VmRSS:'):return int(line.split()[1])
    except OSError:return 0
    return 0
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
def run(engine,domain,payload,count,reliable=True,keep_last=False,timeout=60,drop=0):
    prog=engines[engine]
    e={**os.environ,'DDSZ_BENCH_HOLD_PONG':'1'}
    if keep_last:e['DDSZ_BENCH_KEEP_LAST']='1'
    base=['taskset','-c','13',str(prog)]
    rx_args=base+['pong',str(domain),str(count),str(payload),str(int(reliable)),'0',str(timeout)]
    if drop:rx_args.append(str(drop))
    rx=subprocess.Popen(rx_args,stdout=subprocess.PIPE,stderr=subprocess.STDOUT,text=True,bufsize=1,stdin=subprocess.PIPE,start_new_session=True,env=e)
    if not wait_ready(rx,timeout):
        rx.kill();rx.communicate();return None
    tx_args=['taskset','-c','12',str(prog),'ping',str(domain),str(count),str(payload),str(int(reliable)),'0',str(timeout)]
    if drop:tx_args.append(str(drop))
    tx=subprocess.Popen(tx_args,stdout=subprocess.PIPE,stderr=subprocess.STDOUT,text=True,env=e)
    peak_rx=peak_tx=0
    while tx.poll() is None:
        peak_rx=max(peak_rx,rss_kb(rx.pid));peak_tx=max(peak_tx,rss_kb(tx.pid))
        time.sleep(0.01)
    peak_rx=max(peak_rx,rss_kb(rx.pid));peak_tx=max(peak_tx,rss_kb(tx.pid))
    out=tx.communicate()[0]
    try:rx.communicate(input='',timeout=timeout)
    except subprocess.TimeoutExpired:
        try:os.killpg(os.getpgid(rx.pid),signal.SIGKILL)
        except OSError:pass
        rx.communicate()
    for line in out.splitlines():
        try:j=json.loads(line)
        except ValueError:continue
        if j.get('role')=='ping' and not j.get('ready'):
            return {'engine':engine,'payload':payload,'reliable':reliable,'keep_last':keep_last,
                    'p50_us':j['p50_ns']/1000,'p99_us':j['p99_ns']/1000,
                    'peak_rss_mb_rx':round(peak_rx/1024,1),'peak_rss_mb_tx':round(peak_tx/1024,1)}
    return {'engine':engine,'payload':payload,'reliable':reliable,'keep_last':keep_last,'error':out[-200:]}
out=[]
# Cross-engine fragmented reliable ping: 64 KiB needs three DATA_FRAG datagrams.
for i,engine in enumerate(engines):
    for repeat in range(3):
        r=run(engine,220+i*3+repeat,65536,3000,reliable=True)
        out.append(r);print(json.dumps(r),flush=True)
# ddsz KEEP_ALL payload sweep, reliable versus best-effort.
sweep_domain=200
for payload in (1024,32744,65536):
    for reliable in (True,False):
        for repeat in range(2):
            r=run('ddsz',sweep_domain,payload,3000,reliable=reliable)
            sweep_domain+=1
            out.append(r);print(json.dumps(r),flush=True)
pathlib.Path('/nav_env/project-z/ddsz/bench/protocol/evidence/history-chunks.json').write_text(json.dumps(out,indent=2)+'\n')

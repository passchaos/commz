import json,os,pathlib,selectors,signal,subprocess,time
# 1 MiB payload ping across the three engines. The sample needs 34 DATA_FRAG
# datagrams, so this covers large fragmented round trips and history retention.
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
def run(engine,domain,payload,count,reliable,timeout=120):
    prog=engines[engine]
    e={**os.environ,'DDSZ_BENCH_HOLD_PONG':'1'}
    rx=subprocess.Popen(['taskset','-c','13',str(prog),'pong',str(domain),str(count),str(payload),str(int(reliable)),'0',str(timeout)],stdout=subprocess.PIPE,stderr=subprocess.STDOUT,text=True,bufsize=1,stdin=subprocess.PIPE,start_new_session=True,env=e)
    if not wait_ready(rx,timeout):
        rx.kill();rx.communicate();return {'engine':engine,'reliable':reliable,'error':'no ready'}
    tx=subprocess.Popen(['taskset','-c','12',str(prog),'ping',str(domain),str(count),str(payload),str(int(reliable)),'0',str(timeout)],stdout=subprocess.PIPE,stderr=subprocess.STDOUT,text=True,env=e)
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
            return {'engine':engine,'payload':payload,'reliable':reliable,
                    'p50_us':round(j['p50_ns']/1000,1),'p99_us':round(j['p99_ns']/1000,1),
                    'peak_rss_mb_rx':round(peak_rx/1024,1),'peak_rss_mb_tx':round(peak_tx/1024,1)}
    return {'engine':engine,'reliable':reliable,'error':out[-200:]}
out=[]
index=0
for reliable in (True,False):
    for engine in engines:
        for repeat in range(3):
            # DDS domain ids must keep the derived ports inside u16.
            domain=200+index%32
            index+=1
            r=run(engine,domain,1048000,300,reliable)
            out.append(r);print(json.dumps(r),flush=True)
pathlib.Path(root/'bench/protocol/evidence/megabyte-ping.json').write_text(json.dumps(out,indent=2)+'\n')

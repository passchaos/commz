import json,pathlib,selectors,signal,subprocess,statistics,time
ROOT=pathlib.Path('/nav_env/project-z/ddsz')
progs={'ddsz':ROOT/'zig-out/bin/ddsz-protocol-bench',
       'fastdds':pathlib.Path('/tmp/ddsz-protocol-bench/fastdds-protocol'),
       'cyclone':pathlib.Path('/tmp/ddsz-protocol-bench/cyclone-protocol')}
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
def run(engine,domain,payload,count,reliable,timeout=60):
    prog=progs[engine]
    rx=subprocess.Popen(['taskset','-c','13',str(prog),'pong',str(domain),str(count),str(payload),str(int(reliable)),'0',str(timeout)],stdout=subprocess.PIPE,stderr=subprocess.STDOUT,text=True,bufsize=1,stdin=subprocess.PIPE,start_new_session=True,env={**__import__('os').environ,'DDSZ_BENCH_HOLD_PONG':'1'})
    if not wait_ready(rx,timeout):
        rx.kill();rx.communicate();return None,'no-ready'
    try:
        tx=subprocess.run(['taskset','-c','12',str(prog),'ping',str(domain),str(count),str(payload),str(int(reliable)),'0',str(timeout)],stdout=subprocess.PIPE,stderr=subprocess.STDOUT,text=True,timeout=timeout*2)
    except subprocess.TimeoutExpired:
        rx.kill();rx.communicate();return None,'tx-timeout'
    try:out,_=rx.communicate(input='',timeout=timeout)
    except subprocess.TimeoutExpired:
        try:__import__('os').killpg(__import__('os').getpgid(rx.pid),signal.SIGKILL)
        except OSError:pass
        out,_=rx.communicate()
    for line in tx.stdout.splitlines():
        try:j=json.loads(line)
        except ValueError:continue
        if j.get('role')=='ping' and not j.get('ready'):return j,''
    return None,tx.stdout[-160:]
rows=[]
for rep in range(2):
    for engine in ('ddsz','cyclone','fastdds'):
        for reliable in (True,False):
            domain=150+rep*10+{'ddsz':0,'cyclone':1,'fastdds':2}[engine]
            r,err=run(engine,domain,65536,200,reliable)
            row={'engine':engine,'rep':rep,'reliable':reliable}
            if r:row.update(p50_us=r['p50_ns']/1000,p99_us=r['p99_ns']/1000,count=r['count'])
            else:row['error']=err
            rows.append(row);pathlib.Path('/tmp/frag_ping.json').write_text(json.dumps(rows,indent=2)+'\n')
            print(json.dumps(row),flush=True)
for reliable in (True,False):
    for engine in ('ddsz','fastdds','cyclone'):
        v=[r['p50_us'] for r in rows if r['reliable']==reliable and r['engine']==engine and 'p50_us' in r]
        if v:print('rel',reliable,engine,'p50_us',[round(x,1) for x in v])

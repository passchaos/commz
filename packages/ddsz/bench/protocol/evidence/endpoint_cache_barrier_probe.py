import json,os,pathlib,selectors,signal,subprocess,statistics,time
progs={'cache8':pathlib.Path('/tmp/bench-cache8'),'cache16':pathlib.Path('/tmp/bench-cache16-final')}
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
def run(prog,domain,writers,total=4000,payload=256,batch=True,timeout=30):
    per=total//writers
    e=os.environ.copy();e['DDSZ_BENCH_PARTICIPANT_ID']='0';e['DDSZ_BENCH_MULTI_WRITERS']='1';e['DDSZ_BENCH_TOTAL']=str(total)
    sub=subprocess.Popen(['taskset','-c','13',str(prog),'sub',str(domain),str(total),str(payload),'1',str(int(batch)),str(timeout)],stdout=subprocess.PIPE,stderr=subprocess.STDOUT,text=True,bufsize=1,env=e,start_new_session=True)
    if not wait_ready(sub,timeout):
        sub.kill();sub.communicate();return None
    at=time.monotonic_ns()+300_000_000
    pubs=[]
    for w in range(writers):
        pe=os.environ.copy();pe['DDSZ_BENCH_PARTICIPANT_ID']=str(w+1);pe['DDSZ_BENCH_SEQ_BASE']=str(w*per);pe['DDSZ_BENCH_TOTAL']=str(total);pe['DDSZ_BENCH_START_NS']=str(at)
        pubs.append(subprocess.Popen(['taskset','-c','12',str(prog),'pub',str(domain),str(per),str(payload),'1',str(int(batch)),str(timeout)],stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL,env=pe,start_new_session=True))
    for p in pubs:
        try:p.communicate(timeout=timeout+20)
        except subprocess.TimeoutExpired:
            try:os.killpg(os.getpgid(p.pid),signal.SIGKILL)
            except OSError:pass
            p.communicate()
    try:out,_=sub.communicate(timeout=timeout+20)
    except subprocess.TimeoutExpired:
        try:os.killpg(os.getpgid(sub.pid),signal.SIGKILL)
        except OSError:pass
        out,_=sub.communicate()
    for line in out.splitlines():
        try:j=json.loads(line)
        except ValueError:continue
        if j.get('role')=='sub':return j
    return None
rows=[]
for rep in range(4):
    for writers in (1,2,4,8):
        for variant in (('cache8','cache16') if rep%2==0 else ('cache16','cache8')):
            domain=150+writers*5+(0 if variant=='cache8' else 3)
            r=run(progs[variant],domain,writers)
            row={'variant':variant,'writers':writers,'rep':rep}
            if r:row.update(ms=r['elapsed_ns']/1e6,lost=r['lost'],received=r['received'])
            rows.append(row);pathlib.Path('/tmp/cache_ab3.json').write_text(json.dumps(rows,indent=2)+'\n')
            print(json.dumps(row),flush=True)
for writers in (1,2,4,8):
    for variant in ('cache8','cache16'):
        v=[r['ms'] for r in rows if r['writers']==writers and r['variant']==variant and 'ms' in r]
        if v:print('writers',writers,variant,'median',round(statistics.median(v),2),'ms',[round(x,2) for x in v])

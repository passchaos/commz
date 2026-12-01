import json,os,pathlib,selectors,signal,subprocess,statistics,time
progs={'cache1':pathlib.Path('/tmp/bench-cache1'),'cache8':pathlib.Path('/tmp/bench-cache8')}
def wait_ready(p,timeout):
    sel=selectors.DefaultSelector();sel.register(p.stdout,selectors.EVENT_READ);lines=[];deadline=time.monotonic()+timeout
    try:
        while time.monotonic()<deadline:
            if not sel.select(max(0,deadline-time.monotonic())):break
            line=p.stdout.readline()
            if not line:break
            lines.append(line)
            if '"ready":true' in line:return True
    finally:sel.close()
    return False
def run(prog,domain,writers,total=2000,payload=256,batch=True,timeout=30):
    per=total//writers
    e=os.environ.copy();e['DDSZ_BENCH_PARTICIPANT_ID']='0';e['DDSZ_BENCH_MULTI_WRITERS']='1';e['DDSZ_BENCH_TOTAL']=str(total)
    sub=subprocess.Popen(['taskset','-c','13',str(prog),'sub',str(domain),str(total),str(payload),'1',str(int(batch)),str(timeout)],stdout=subprocess.PIPE,stderr=subprocess.STDOUT,text=True,bufsize=1,env=e,start_new_session=True)
    if not wait_ready(sub,timeout):
        sub.kill();sub.communicate();return None
    pubs=[]
    for w in range(writers):
        pe=os.environ.copy();pe['DDSZ_BENCH_PARTICIPANT_ID']=str(w+1);pe['DDSZ_BENCH_SEQ_BASE']=str(w*per);pe['DDSZ_BENCH_TOTAL']=str(total)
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
for rep in range(3):
    for writers in (1,2,4):
        for variant in (('cache1','cache8') if rep%2==0 else ('cache8','cache1')):
            domain=150+writers*10+(0 if variant=='cache1' else 5)
            r=run(progs[variant],domain,writers)
            row={'variant':variant,'writers':writers,'rep':rep}
            if r:row.update(ms=r['elapsed_ns']/1e6,lost=r['lost'],received=r['received'])
            rows.append(row);pathlib.Path('/tmp/cache_ab.json').write_text(json.dumps(rows,indent=2)+'\n')
            print(json.dumps(row),flush=True)
for writers in (1,2,4):
    for variant in ('cache1','cache8'):
        v=[r['ms'] for r in rows if r['writers']==writers and r['variant']==variant and 'ms' in r]
        if v:print('writers',writers,variant,'median',round(statistics.median(v),2),'ms',[round(x,2) for x in v])

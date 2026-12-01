import json,os,pathlib,subprocess,statistics
ROOT=pathlib.Path('/nav_env/project-z/ddsz')
progs={'ddsz':ROOT/'zig-out/bin/ddsz-protocol-bench',
       'fastdds':pathlib.Path('/tmp/ddsz-protocol-bench/fastdds-protocol'),
       'cyclone':pathlib.Path('/tmp/ddsz-protocol-bench/cyclone-protocol')}
def run(engine,domain,count,payload,reliable,batch,subs,timeout):
    prog=progs[engine]
    envs=[]
    rx=[]
    for i in range(subs):
        e=os.environ.copy();e['DDSZ_BENCH_PARTICIPANT_ID']=str(i+1);e['DDSZ_BENCH_EXPECT_MATCHES']='1';envs.append(e)
        rx.append(subprocess.Popen(['taskset','-c','13',str(prog),'sub',str(domain),str(count),str(payload),str(int(reliable)),str(int(batch)),str(timeout)],
            stdout=subprocess.PIPE,stderr=subprocess.STDOUT,text=True,bufsize=1,env=e))
    ready=0
    for p in rx:
        for line in p.stdout:
            if '"ready":true' in line:
                ready+=1;break
    e=os.environ.copy();e['DDSZ_BENCH_PARTICIPANT_ID']='0';e['DDSZ_BENCH_EXPECT_MATCHES']=str(subs)
    try:
        subprocess.run(['taskset','-c','12',str(prog),'pub',str(domain),str(count),str(payload),str(int(reliable)),str(int(batch)),str(timeout)],
            stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL,text=True,timeout=timeout*2,env=e)
    except subprocess.TimeoutExpired:
        pass
    rows=[]
    for p in rx:
        out=p.communicate(timeout=timeout+60)[0]
        for line in out.splitlines():
            try:j=json.loads(line)
            except ValueError:continue
            if j.get('role')=='sub':rows.append(j)
    return ready,rows
res=[]
for rep in range(2):
    for engine in ('ddsz','cyclone','fastdds'):
        ready,rows=run(engine,168+rep,2000,256,True,True,4,120)
        ms=[r['elapsed_ns']/1e6 for r in rows];lost=[r['lost'] for r in rows]
        res.append({'engine':engine,'rep':rep,'ready':ready,'subs':len(rows),'ms':ms,'lost':lost})
        print(engine,'rep',rep,'ready',ready,'reported',len(rows),'ms',[round(m,1) for m in ms],'lost',lost,flush=True)
pathlib.Path('/tmp/fanout2.json').write_text(json.dumps(res,indent=2)+'\n')

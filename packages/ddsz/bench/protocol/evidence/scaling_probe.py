import json,os,pathlib,subprocess,time
ROOT=pathlib.Path('/nav_env/project-z/ddsz')
progs={'ddsz':ROOT/'zig-out/bin/ddsz-protocol-bench',
       'fastdds':pathlib.Path('/tmp/ddsz-protocol-bench/fastdds-protocol'),
       'cyclone':pathlib.Path('/tmp/ddsz-protocol-bench/cyclone-protocol')}
def run(engine,domain,subs,timeout=60):
    prog=progs[engine];t0=time.monotonic()
    rx=[]
    for i in range(subs):
        e=os.environ.copy();e['DDSZ_BENCH_PARTICIPANT_ID']=str(i+1);e['DDSZ_BENCH_EXPECT_MATCHES']='1'
        rx.append(subprocess.Popen(['taskset','-c','13',str(prog),'sub',str(domain),'10','256','1','1',str(timeout)],
            stdout=subprocess.PIPE,stderr=subprocess.STDOUT,text=True,bufsize=1,env=e))
    sub_ready=[]
    for p in rx:
        for line in p.stdout:
            if '"ready":true' in line:
                sub_ready.append(time.monotonic()-t0);break
    e=os.environ.copy();e['DDSZ_BENCH_PARTICIPANT_ID']='0';e['DDSZ_BENCH_EXPECT_MATCHES']=str(subs)
    pub=subprocess.Popen(['taskset','-c','12',str(prog),'pub',str(domain),'10','256','1','1',str(timeout)],
        stdout=subprocess.PIPE,stderr=subprocess.STDOUT,text=True,bufsize=1,env=e)
    pub_ready=None
    for line in pub.stdout:
        if '"ready":true' in line:
            pub_ready=time.monotonic()-t0;break
    for p in rx: p.kill()
    for p in rx: p.communicate()
    pub.kill();pub.communicate()
    return len(sub_ready), (max(sub_ready) if sub_ready else None), pub_ready
out=[]
for rep in range(3):
    for engine in ('ddsz','cyclone','fastdds'):
        n,last_sub,pub=run(engine,175+rep,9)
        out.append({'engine':engine,'rep':rep,'subs_ready':n,'last_sub_ms':last_sub and round(last_sub*1000,1),'writer_all_matched_ms':pub and round(pub*1000,1)})
        print(engine,'rep',rep,'subs_ready',n,'last_sub_ms',out[-1]['last_sub_ms'],'writer_all_ms',out[-1]['writer_all_matched_ms'],flush=True)
pathlib.Path('/tmp/scale.json').write_text(json.dumps(out,indent=2)+'\n')

import json,subprocess,time,statistics,sys,pathlib
progs={'ddsz':pathlib.Path('/nav_env/project-z/ddsz/zig-out/bin/ddsz-protocol-bench'),
       'fastdds':pathlib.Path('/tmp/ddsz-protocol-bench/fastdds-protocol'),
       'cyclone':pathlib.Path('/tmp/ddsz-protocol-bench/cyclone-protocol')}
rows=[]
for rep in range(8):
    for name in ('ddsz','fastdds','cyclone'):
        domain=140+rep
        t0=time.monotonic_ns()
        rx=subprocess.Popen(['taskset','-c','13',str(progs[name]),'sub',str(domain),'1000','256','1','0','30'],
                            stdout=subprocess.PIPE,stderr=subprocess.STDOUT,text=True,bufsize=1)
        tx=subprocess.Popen(['taskset','-c','12',str(progs[name]),'pub',str(domain),'1000','256','1','0','30'],
                            stdout=subprocess.PIPE,stderr=subprocess.STDOUT,text=True,bufsize=1)
        ready_ns=None
        for line in rx.stdout:
            if '"ready":true' in line:
                ready_ns=time.monotonic_ns()-t0
                break
        rows.append({'engine':name,'rep':rep,'ready_ms':ready_ns/1e6 if ready_ns else None})
        rx.kill();tx.kill()
        rx.communicate();tx.communicate()
print(json.dumps(rows))
for name in ('ddsz','fastdds','cyclone'):
    v=[r['ready_ms'] for r in rows if r['engine']==name and r['ready_ms']]
    print(name,'n',len(v),'median_ms',round(statistics.median(v),2),'min',round(min(v),2),'max',round(max(v),2))

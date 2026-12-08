import argparse, hashlib, json, os, pathlib, signal, statistics, subprocess, time

p = argparse.ArgumentParser()
p.add_argument('--out', required=True)
p.add_argument('--mode', choices=['latency', 'throughput', 'resource'], required=True)
a = p.parse_args()
out = pathlib.Path(a.out); out.mkdir(parents=True, exist_ok=True)
root = pathlib.Path('/nav_env/project-z/commz')
programs = [('before', pathlib.Path('/tmp/commz-pre-generation-baseline/commz-ipc-bench')),
            ('after', root / 'zig-out/bin/commz-ipc-bench')]
hashes = {label: hashlib.sha256(binary.read_bytes()).hexdigest() for label, binary in programs}
manifest = {'mode': a.mode, 'date': time.strftime('%Y-%m-%dT%H:%M:%S%z'),
            'binary_sha256': hashes, 'load': os.getloadavg(),
            'cpu_governors': {str(cpu): pathlib.Path(f'/sys/devices/system/cpu/cpu{cpu}/cpufreq/scaling_governor').read_text().strip() for cpu in [6,8]},
            'source_sha256': {str(f.relative_to(root)): hashlib.sha256(f.read_bytes()).hexdigest() for f in [*sorted((root/'packages/ipc/src').rglob('*.zig')), root/'bench/ipc_bench.zig', root/'build.zig']}}
assert set(manifest['cpu_governors'].values()) == {'performance'}
rows = []
shapes = [(False,64,10000000),(True,64,1000000)] if a.mode == 'throughput' else [
    (process, payload, 1000000 if a.mode == 'resource' else count)
    for process in [False,True]
    for payload,count in ([(64,1000000)] if a.mode == 'resource' else [(1,100000),(64,100000),(4096,50000),(1048576,10000)])]
for process,payload,count in shapes:
    for repeat in range(3):
        for label,binary in programs:
            name=f'{label}-{int(process)}-{payload}-{repeat}'
            cmd=[str(binary),'--payload',str(payload),'--iterations',str(count),'--cpu-base','6']
            if a.mode == 'throughput': cmd += ['--process-throughput' if process else '--throughput']
            else:
                cmd += ['--warmup','10000','--spins','0','--blocks','1','--ring','2']
                if process: cmd += ['--processes']
            resource_path=out/(name+'.resource.json')
            run_cmd=(['python3','/tmp/commz-resource-one.py',str(resource_path),*cmd] if a.mode=='resource' else cmd)
            start=time.monotonic()
            process_run=subprocess.Popen(run_cmd,cwd=root,stdout=subprocess.PIPE,stderr=subprocess.STDOUT,start_new_session=True)
            try:
                data,_=process_run.communicate(timeout=60); code=process_run.returncode
            except subprocess.TimeoutExpired:
                os.killpg(process_run.pid, signal.SIGKILL)
                data,_=process_run.communicate(); code='timeout'
            log=out/(name+'.log');log.write_bytes(data)
            row={'label':label,'process':process,'payload':payload,'repeat':repeat,'command':run_cmd,'exit':code,
                 'elapsed_s':time.monotonic()-start,'binary_sha256':hashes[label],'log_sha256':hashlib.sha256(data).hexdigest(),
                 'output':data.decode(errors='replace')}
            if resource_path.exists():
                raw_resource=resource_path.read_text()
                try: row['resource']=json.loads(raw_resource)
                except json.JSONDecodeError: row['resource_output']=raw_resource
            rows.append(row)
            (out/'results.json').write_text(json.dumps({'manifest':manifest,'runs':rows},indent=2)+'\n')
            print(json.dumps(row),flush=True)
            if code != 0: raise SystemExit(1)

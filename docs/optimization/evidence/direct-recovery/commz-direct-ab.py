import argparse, hashlib, json, subprocess, time
from pathlib import Path

p = argparse.ArgumentParser()
p.add_argument('--out', required=True)
p.add_argument('--spins', default='0')
p.add_argument('--iterations', default='100000')
p.add_argument('--repeat', type=int, default=3)
p.add_argument('--cpu-base', default='6')
p.add_argument('--trace', action='store_true')
p.add_argument('--payload', default='64')
p.add_argument('--warmup', default='10000')
p.add_argument('--processes', action='store_true')
p.add_argument('--resources', action='store_true')
p.add_argument('--baseline', default='/nav_env/project-z/commz/zig-out/bin/commz-ipc-bench')
p.add_argument('--candidate', default='/nav_env/project-z/.commz-direct-stage-_lk6lrra/zig-out/bin/commz-ipc-bench')
a = p.parse_args()
out = Path(a.out); out.mkdir(parents=True, exist_ok=True)
binaries = {
    'baseline': Path(a.baseline),
    'candidate': Path(a.candidate),
}
manifest = {'runs': []}
for repeat in range(1, a.repeat + 1):
    for label, binary in binaries.items():
        cmd = [str(binary), '--payload', a.payload, '--iterations', a.iterations,
               '--warmup', a.warmup, '--spins', a.spins, '--cpu-base', a.cpu_base,
               '--blocks', '1', '--ring', '2']
        if a.processes:
            cmd.append('--processes')
        trace = out / f'{label}-{repeat}.strace'
        executed = ['strace', '-f', '-c', '-o', str(trace)] + cmd if a.trace else cmd
        resource_log = out / f'{label}-{repeat}.resources.json'
        log = out / f'{label}-{repeat}.log'
        start = time.time()
        with log.open('wb') as stream:
            if a.resources:
                import os
                result = subprocess.Popen(executed, stdout=stream, stderr=subprocess.STDOUT)
                _, status, usage = os.wait4(result.pid, 0)
                result.returncode = os.waitstatus_to_exitcode(status)
                resource_log.write_text(json.dumps({'user_s': usage.ru_utime, 'sys_s': usage.ru_stime,
                    'max_rss_kb': usage.ru_maxrss, 'voluntary_switches': usage.ru_nvcsw,
                    'involuntary_switches': usage.ru_nivcsw}) + '\n')
            else:
                result = subprocess.run(executed, stdout=stream, stderr=subprocess.STDOUT, timeout=60)
        record = {'label': label, 'repeat': repeat, 'exit': result.returncode,
                  'elapsed_s': time.time() - start, 'command': executed,
                  'binary_sha256': hashlib.sha256(binary.read_bytes()).hexdigest(),
                  'log_sha256': hashlib.sha256(log.read_bytes()).hexdigest(),
                  'output': log.read_text(errors='replace')}
        if a.trace:
            record['trace'] = trace.read_text()
        if a.resources:
            record['resources'] = json.loads(resource_log.read_text())
        manifest['runs'].append(record)
        (out / 'results.json').write_text(json.dumps(manifest, indent=2) + '\n')
        print(json.dumps(record), flush=True)
        if result.returncode:
            raise SystemExit(result.returncode)

#!/usr/bin/env python3
"""Checked two-process UDP comparison; records all runs and their fingerprints."""
import argparse, hashlib, json, os, pathlib, platform, selectors, statistics, subprocess, time
ROOT = pathlib.Path(__file__).resolve().parents[2]


def command(args, cwd=ROOT):
    subprocess.run(args, cwd=cwd, check=True)


def build(directory, fastdds, fastcdr, cyclone):
    command(['zig','build','protocol-bench','-Doptimize=ReleaseFast'])
    command(['cmake','-S','bench/protocol','-B',str(directory),'-DCMAKE_BUILD_TYPE=Release',
             '-DCMAKE_PREFIX_PATH='+str(fastdds)+';'+str(fastcdr)+';'+str(cyclone)])
    command(['cmake','--build',str(directory),'-j','2'])
    command([str(cyclone/'bin/idlc'),'-o',str(directory),'bench/protocol/Frame.idl'])
    command(['gcc','-O3','-I'+str(cyclone/'include'),'-c',str(directory/'Frame.c'),'-o',str(directory/'Frame.o')])
    command(['g++','-O3','-std=c++17','-I'+str(cyclone/'include'),'-I'+str(directory),
             'bench/protocol/main.cpp','bench/protocol/cyclone.cpp',str(directory/'Frame.o'),
             '-L'+str(cyclone/'lib'),'-lddsc','-Wl,-rpath,'+str(cyclone/'lib'),'-o',str(directory/'cyclone-protocol')])


def ready(process, timeout):
    selector=selectors.DefaultSelector();selector.register(process.stdout,selectors.EVENT_READ)
    lines=[]; deadline=time.monotonic()+timeout
    try:
        while time.monotonic()<deadline:
            if not selector.select(max(0,deadline-time.monotonic())):break
            line=process.stdout.readline()
            if not line:break
            lines.append(line)
            try:
                if json.loads(line).get('ready'):return ''.join(lines)
            except (ValueError,AttributeError):pass
    finally:selector.close()
    raise RuntimeError('peer not ready: '+''.join(lines))


def result(text, role):
    rows=[]
    for line in text.splitlines():
        try:row=json.loads(line)
        except ValueError:continue
        if row.get('role')==role and not row.get('ready'):rows.append(row)
    if len(rows)!=1:raise RuntimeError('missing result for '+role+': '+text)
    return rows[0]


def run_pair(programs, tx, rx, role, domain, count, payload, reliable, batched, cpus, logs, timeout=30, tag="", tx_extra=(), rx_extra=()):
    other='pong' if role=='ping' else 'sub'
    def argv(engine, side, cpu):
        return ['taskset','-c',str(cpu),str(programs[engine]),side,str(domain),str(count),str(payload),str(int(reliable)),str(int(batched)),str(timeout)]+list(tx_extra if side==role else rx_extra)
    receiver_env=os.environ.copy()
    if other=='pong':receiver_env['DDSZ_BENCH_HOLD_PONG']='1'
    receiver=subprocess.Popen(argv(rx,other,cpus[1]),cwd=ROOT,stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=subprocess.STDOUT,text=True,bufsize=1,env=receiver_env)
    tx_text=''; rx_text=''
    key=f'{domain}-{tx}-{rx}-{role}-{payload}-{int(reliable)}-{int(batched)}'+('-'+tag if tag else '')
    try:
        try:rx_text=ready(receiver,timeout)
        except RuntimeError as error:
            rx_text=str(error)+'\n'
            raise
        try:
            sender=subprocess.run(argv(tx,role,cpus[0]),cwd=ROOT,stdout=subprocess.PIPE,stderr=subprocess.STDOUT,text=True,timeout=timeout*3)
        except subprocess.TimeoutExpired as error:
            tx_text=error.stdout or ''
            if isinstance(tx_text,bytes):tx_text=tx_text.decode(errors='replace')
            raise
        tx_text=sender.stdout
        # Pong must retain its writer while Ping validates the final reply.
        # EOF releases all adapters only after the sender has completed.
        tail,_=receiver.communicate(input='',timeout=timeout*2);rx_text+=tail
        if sender.returncode or receiver.returncode:raise RuntimeError('peer failed '+key+'\n'+tx_text+'\n'+rx_text)
        a=result(tx_text,role);b=result(rx_text,other)
        if a.get('wrong',0) or b.get('wrong',0):raise RuntimeError('invalid payload')
        if role=='pub':
            if a['written']!=count or a['errors'] or a['acked'] is not True or b['received']+b['lost']!=count or b['duplicates']:raise RuntimeError('invalid throughput accounting')
            if reliable and b['lost']:raise RuntimeError('reliable loss')
            metric=b['received']*1e9/b['elapsed_ns']; metric_name='delivered_per_second'
        else:
            if a['count']!=count or b['received']!=count+500:raise RuntimeError('invalid latency accounting')
            metric=a['p50_ns'];metric_name='p50_ns'
        return {'tx':tx,'rx':rx,'workload':role,'payload':payload,'reliable':reliable,'batched':batched,
                metric_name:metric,'sender':a,'receiver':b,'logs':key}
    finally:
        if receiver.poll() is None:
            receiver.terminate()
            try:tail,_=receiver.communicate(timeout=5)
            except subprocess.TimeoutExpired:
                receiver.kill();tail,_=receiver.communicate()
            rx_text+=tail
        (logs/(key+'-tx.log')).write_text(tx_text);(logs/(key+'-rx.log')).write_text(rx_text)


def revision(path):
    try:return subprocess.check_output(['git','-C',str(path),'rev-parse','HEAD'],text=True).strip()
    except subprocess.CalledProcessError:return None


def build_info(program):
    return json.loads(subprocess.check_output([str(program), '--build-info'],
                                             stderr=subprocess.STDOUT, text=True))


def shared_libraries(programs):
    paths=set()
    for engine in ('fastdds','cyclone'):
        listing=subprocess.check_output(['ldd',str(programs[engine])],text=True)
        for line in listing.splitlines():
            words=line.split('=>')[-1].split()
            if words and words[0].startswith('/'):
                paths.add(pathlib.Path(words[0]).resolve())
    return {str(p):hashlib.sha256(p.read_bytes()).hexdigest() for p in sorted(paths)}


def main():
    parser=argparse.ArgumentParser()
    parser.add_argument('--build-dir',type=pathlib.Path,default=pathlib.Path('/tmp/ddsz-protocol-bench'))
    parser.add_argument('--fastdds',type=pathlib.Path,default=pathlib.Path('/tmp/ddsz-fastdds-reference/install'))
    parser.add_argument('--fastcdr',type=pathlib.Path,default=pathlib.Path('/tmp/ddsz-fastcdr-reference/install'))
    parser.add_argument('--cyclone',type=pathlib.Path,default=pathlib.Path('/opt/ros/humble'))
    parser.add_argument('--cpus',default='12,13');parser.add_argument('--repeats',type=int,default=3)
    parser.add_argument('--count',type=int,default=100000);parser.add_argument('--latency-count',type=int,default=5000)
    parser.add_argument('--payloads',default='256,1024,4096');parser.add_argument('--domain',type=int,default=205)
    parser.add_argument('--output',type=pathlib.Path,default=ROOT/'bench/protocol/results.json')
    parser.add_argument('--skip-build',action='store_true');parser.add_argument('--validate-only',action='store_true')
    args=parser.parse_args();cpus=tuple(map(int,args.cpus.split(',')))
    if len(cpus)!=2 or len(set(cpus))!=2 or not set(cpus)<=os.sched_getaffinity(0):raise RuntimeError('two available distinct CPUs required')
    if not args.skip_build:build(args.build_dir,args.fastdds,args.fastcdr,args.cyclone)
    logs=args.output.with_suffix('.logs');logs.mkdir(parents=True,exist_ok=True)
    programs={'ddsz':ROOT/'zig-out/bin/ddsz-protocol-bench','fastdds':args.build_dir/'fastdds-protocol','cyclone':args.build_dir/'cyclone-protocol'}
    ddsz_build=build_info(programs['ddsz'])
    if not args.validate_only and (ddsz_build['library_mode']!='ReleaseFast' or ddsz_build['adapter_mode']!='ReleaseFast'):
        raise RuntimeError('performance measurements require a ReleaseFast adapter and DDS library; run zig build protocol-bench -Doptimize=ReleaseFast')
    source={str(p.relative_to(ROOT)):hashlib.sha256(p.read_bytes()).hexdigest() for p in sorted((ROOT/'bench/protocol').glob('*')) if p.is_file() and p.suffix in ('.zig','.cpp','.hpp','.idl','.py','.txt')}
    manifest={'date':time.strftime('%Y-%m-%dT%H:%M:%S%z'),'uname':platform.uname()._asdict(),'cpus':cpus,'load':os.getloadavg(),
              'ddsz_revision':revision(ROOT),'fastdds_revision':revision(args.fastdds.parent),'fastcdr_revision':revision(args.fastcdr.parent),
              'cyclone_version':'0.10.5 (installed ROS 2 Humble; generated IDL header verified)',
              'binary_sha256':{e:hashlib.sha256(p.read_bytes()).hexdigest() for e,p in programs.items()},'source_sha256':source,
              'ddsz_build':ddsz_build,
              'shared_library_sha256':shared_libraries(programs),
              'build_source_sha256':{name:hashlib.sha256((ROOT/name).read_bytes()).hexdigest() for name in ('build.zig','build.zig.zon')},
              'cpu_governors':{cpu:(pathlib.Path(f'/sys/devices/system/cpu/cpu{cpu}/cpufreq/scaling_governor').read_text().strip()) for cpu in cpus},
              'library_sha256':{str(p.relative_to(ROOT)):hashlib.sha256(p.read_bytes()).hexdigest() for p in sorted((ROOT/'src').rglob('*.zig'))},
              'dependency_library_sha256':{
                  name:{str(p.relative_to(ROOT.parent/name)):hashlib.sha256(p.read_bytes()).hexdigest()
                        for p in sorted((ROOT.parent/name/'src').rglob('*.zig'))}
                  for name in ('ipc','discovery')},
              'transport':('DDS local IPC where negotiated, UDPv4 loopback otherwise' if os.environ.get('DDSZ_BENCH_LOCAL_IPC') == '1' else 'UDPv4 loopback; shared memory and data sharing disabled'),
              'ddsz_local_ipc':os.environ.get('DDSZ_BENCH_LOCAL_IPC') == '1',
              'max_datagram':32768,'fragment_size':31000,
              'history':'KEEP_ALL, max_samples=32768','clock':'CLOCK_MONOTONIC; same host','count':args.count,'latency_count':args.latency_count,
              'warmup':500,'repeats':args.repeats}
    rows=[];failures=[]
    def save():args.output.parent.mkdir(parents=True,exist_ok=True);args.output.write_text(json.dumps({'manifest':manifest,'runs':rows,'failures':failures},indent=2)+'\n')
    def measure(engine,role,count,payload,reliable,batched,repeat):
        try:
            row=run_pair(programs,engine,engine,role,args.domain,count,payload,reliable,batched,cpus,logs,tag=f'r{repeat}')
            row['repeat']=repeat;rows.append(row);print(json.dumps(row),flush=True)
        except Exception as error:
            failure={'tx':engine,'rx':engine,'workload':role,'payload':payload,'reliable':reliable,'batched':batched,
                     'repeat':repeat,'error':str(error),'logs':f'{args.domain}-{engine}-{engine}-{role}-{payload}-{int(reliable)}-{int(batched)}-r{repeat}'}
            failures.append(failure);print(json.dumps({'failed':failure}),flush=True)
        save()
    try:
        if args.validate_only:
            for tx in programs:
                for rx in programs:
                    for role in ('pub','ping'):
                        row=run_pair(programs,tx,rx,role,args.domain,1000 if role=='pub' else 50,256,True,False,cpus,logs)
                        rows.append(row);save();print(json.dumps(row),flush=True)
        else:
            engines=list(programs)
            for repeat in range(args.repeats):
                order=engines[repeat%3:]+engines[:repeat%3]
                for payload in map(int,args.payloads.split(',')):
                    for reliable in (False,True):
                        for batched in (False,True):
                            for engine in order:
                                measure(engine,'pub',args.count,payload,reliable,batched,repeat)
                for reliable in (False,True):
                    for engine in order:
                        measure(engine,'ping',args.latency_count,256,reliable,False,repeat)
    finally:save()
    if failures:raise RuntimeError(f'{len(failures)} benchmark cases failed; see {args.output}')
if __name__=='__main__':main()

import os,pathlib,subprocess,sys
root=pathlib.Path('/nav_env/project-z/commz')
out=pathlib.Path(sys.argv[1]) if len(sys.argv)>1 else root/'docs/optimization/evidence/generation-exhaustion/sdk-interop.json'
env=os.environ.copy()
for name in list(env):
 if name.startswith('DDSZ_BENCH_'): del env[name]
registry='/tmp/ddsz-generation-sdk-'+str(os.getpid())
pathlib.Path(registry).mkdir(exist_ok=True)
env['DDSZ_BENCH_LOCAL_IPC']='1'
env['DDSZ_BENCH_IPC_REGISTRY']=registry
cmd=['python3','bench/protocol/benchmark.py','--skip-build','--validate-only','--cpus','6,8','--domain','206','--output',str(out)]
result=subprocess.run(cmd,cwd=root/'packages/ddsz',env=env)
sys.exit(result.returncode)

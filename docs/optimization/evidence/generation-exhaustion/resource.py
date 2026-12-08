import json, pathlib, resource, subprocess, sys

out=pathlib.Path(sys.argv[1])
result=subprocess.run(sys.argv[2:],stdout=subprocess.PIPE,stderr=subprocess.STDOUT)
usage=resource.getrusage(resource.RUSAGE_CHILDREN)
out.write_text(json.dumps({'user_s':usage.ru_utime,'system_s':usage.ru_stime,
                          'rss_kib':usage.ru_maxrss,
                          'scope':'benchmark and waited descendants; largest process RSS'},indent=2)+'\n')
sys.stdout.buffer.write(result.stdout);sys.stdout.buffer.flush()
sys.exit(result.returncode)

from pathlib import Path
import subprocess, sys

root = Path('/nav_env/project-z/commz')
checks = [
    ('ipc-debug', 'packages/ipc', ['zig', 'build', 'test', '-j1', '--summary', 'all']),
    ('ipc-release', 'packages/ipc', ['zig', 'build', 'test', '-Doptimize=ReleaseFast', '-j1', '--summary', 'all']),
    ('dds-generation-debug', 'packages/ddsz', ['zig', 'build', 'test-integration', '-Dtest-filter=generation', '-j1', '--summary', 'all']),
    ('dds-unit-release', 'packages/ddsz', ['zig', 'build', 'test', '-Doptimize=ReleaseFast', '-j1', '--summary', 'all']),
    ('dds-integration-release', 'packages/ddsz', ['zig', 'build', 'test-integration', '-Doptimize=ReleaseFast', '-j1', '--summary', 'all']),
    ('ros2-debug', 'packages/ros2-client', ['zig', 'build', 'test', '-j1', '--summary', 'all']),
    ('discovery-debug', 'packages/discovery', ['zig', 'build', 'test', '-j1', '--summary', 'all']),
    ('root-debug', '.', ['zig', 'build', 'test', '-j1', '--summary', 'all']),
    ('protocol-build-release', 'packages/ddsz', ['zig', 'build', 'protocol-bench', '-Doptimize=ReleaseFast', '-j1', '--summary', 'all']),
]
for name, directory, command in checks:
    print('VERIFY ' + name, flush=True)
    cmd = [sys.executable, '/tmp/commz-run-check.py', '--cwd', str(root / directory),
           '--log', '/tmp/commz-direct-main-' + name + '.log', '--'] + command
    result = subprocess.run(cmd)
    if result.returncode:
        raise SystemExit(result.returncode)

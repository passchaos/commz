"""Check actor lifetime while the driver verifies the final ping reply."""
import os
import pathlib
import tempfile
import unittest

from benchmark import run_pair


class ActorLifetimeTests(unittest.TestCase):
    def probe(self, sender_fails):
        with tempfile.TemporaryDirectory() as directory:
            root = pathlib.Path(directory)
            actor = root / 'actor.py'
            closed = root / 'closed'
            actor.write_text(f'''#!/usr/bin/env python3
import json,pathlib,sys,time
closed=pathlib.Path({str(closed)!r})
role=sys.argv[1];count=int(sys.argv[3])
print(json.dumps({{'ready':True,'role':role}}),flush=True)
time.sleep(0.01)
if role=='pong':
 print(json.dumps({{'role':'pong','received':count+500,'wrong':0}}),flush=True)
 sys.stdin.read()
 closed.write_text('released')
else:
 time.sleep(0.03)
 if closed.exists():sys.exit('pong closed before final reply validation')
 if {sender_fails!r}:sys.exit('sender validation failed')
 print(json.dumps({{'role':'ping','count':count,'p50_ns':1,'wrong':0}}),flush=True)
''')
            actor.chmod(0o755)
            cpus = tuple(sorted(os.sched_getaffinity(0))[:2])
            if len(cpus) < 2:
                self.skipTest('two CPUs required by the actor harness')
            logs = root / 'logs'
            logs.mkdir()
            if sender_fails:
                with self.assertRaisesRegex(RuntimeError, 'sender validation failed'):
                    run_pair({'probe': actor}, 'probe', 'probe', 'ping', 0,
                             5, 256, True, False, cpus, logs)
            else:
                row = run_pair({'probe': actor}, 'probe', 'probe', 'ping', 0,
                               5, 256, True, False, cpus, logs)
                self.assertEqual(row['sender']['count'], 5)
                self.assertEqual(row['receiver']['received'], 505)
            self.assertEqual(closed.read_text(), 'released')
            self.assertEqual(len(list(logs.glob('*.log'))), 2)

    def test_pong_remains_alive_until_sender_validates_final_reply(self):
        self.probe(False)

    def test_sender_failure_releases_pong_and_preserves_both_logs(self):
        self.probe(True)


if __name__ == '__main__':
    unittest.main()

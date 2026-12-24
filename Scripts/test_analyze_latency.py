import subprocess
import sys
import unittest
from pathlib import Path


def analyze(log):
    return subprocess.run(
        [sys.executable, str(Path(__file__).with_name('analyze-latency'))],
        check=False, input=log, capture_output=True, text=True,
    )


class LatencyTest(unittest.TestCase):
    def test_partial_records_do_not_replace_valid_samples(self):
        result = analyze(
            'host: PuriStage 1,I,Q,100,1000,2000,3000,4000,5000,6000,7000\n'
            'PuriStage 1,I,Q,100,1,2,3,4,5,6,7bad\n'
            'PuriStage 2,P,T,100,1000,\n'
            'PuriStage 3,M,T,0,0,0,0,0,-,1,2\n'
            'PuriOut 1,9bad\n'
            'camera: PuriOut 1,8000\n'
            'PuriOut 1,9000\n'
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('clock calibration: 1\n', result.stdout)
        for pct in ('p50', 'p95'):
            self.assertIn(f'phone 1 {pct} 1.0 1.0 1.0 1.0 1.0 6.0 7.0 8.0 26.0',
                          ' '.join(result.stdout.split()))

    def test_signed_time_and_out_of_order_output(self):
        result = analyze('PuriOut 2,3000\nPuriStage 2,M,T,0,0,0,0,0,-1000,0,0\n')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('Mac 1 p50 0.0 0.0 0.0 0.0 -1.0 0.0 0.0 3.0 2.0',
                      ' '.join(result.stdout.split()))

    def test_incomplete_input_reports_no_match(self):
        result = analyze('PuriStage 1,I,Q,1,,\nPuriOut 1,8000\n')
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(result.stderr.strip(), 'No matching camera output timestamps')

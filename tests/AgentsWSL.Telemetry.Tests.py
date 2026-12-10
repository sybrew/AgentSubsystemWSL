"""Fixture counters for WSL telemetry. No writes to /proc, /sys or user data."""

import runpy
from pathlib import Path
import tempfile
import unittest


source = runpy.run_path(
    str(Path(__file__).resolve().parents[1] / 'guest' / 'resource-telemetry.py')
)


def sample(t, disk=(0, 0), network=None, pressure=None, cpu=(100, 40)):
    return dict(
        Time=t,
        memory=(4096, 1024),
        cpu=cpu,
        disk=('8:32', *disk),
        network=network,
        pressure=pressure or {},
    )


class TelemetryTests(unittest.TestCase):
    def test_jittered_interval_and_pressure_units(self):
        first = sample(10, (100, 500), {2: (3000, 1000)}, {'some': 100, 'full': 20})
        next_ = sample(
            11.25, (2600, 1750), {2: (9250, 1000)}, {'some': 125100, 'full': 25020}, cpu=(350, 140)
        )
        value = source['calculate'](next_, first)
        self.assertEqual(value['MemoryUsedPercent'], 25)
        self.assertEqual(value['CpuPercent'], 40)
        self.assertEqual((value['PsiSomePercent'], value['PsiFullPercent']), (10, 2))
        self.assertEqual((value['DiskRead'], value['DiskWrite']), (2000, 1000))
        self.assertEqual((value['NetRx'], value['NetTx']), (5000, 0))

    def test_first_disconnected_or_stalled_samples_have_no_rates(self):
        for baseline in (None, sample(0), sample(10), sample(11)):
            result = source['calculate'](sample(10), baseline)
            self.assertIsNone(result['DiskRead'])
            self.assertIsNone(result['CpuPercent'])
            self.assertEqual(result['MemoryUsedBytes'], 1024)

    def test_missing_data_does_not_hide_unaffected_series(self):
        first = sample(3, (20, 50), pressure={'some': 40})
        curr = sample(4, (10, 50), pressure={'some': 40})
        result = source['calculate'](curr, first)
        self.assertIsNone(result['DiskRead'])
        self.assertEqual(result['DiskWrite'], 0)
        self.assertIsNone(result['NetRx'])
        self.assertEqual(result['PsiSomePercent'], 0)
        self.assertIsNone(result['PsiFullPercent'])
        curr['disk'] = ('8:48', 30, 60)
        self.assertIsNone(source['calculate'](curr, first)['DiskWrite'])

    def test_network_interfaces_and_reset(self):
        first = sample(3, network={2: (8000, 1000), 3: (500, 300)})
        curr = sample(4, network={2: (0, 1400), 3: (15500, 800)})
        result = source['calculate'](curr, first)
        self.assertIsNone(result['NetRx'])  # Reset even though the sum grew.
        self.assertEqual(result['NetTx'], 900)
        del curr['network'][2]
        self.assertIsNone(source['calculate'](curr, first)['NetTx'])

    def test_proc_and_sysfs_parsers(self):
        with tempfile.TemporaryDirectory() as tmp:
            p = Path(tmp)
            (p / 'meminfo').write_text('MemTotal: 4 kB\nMemFree: 1 kB\nMemAvailable: 3 kB\n')
            (p / 'stat').write_text('cpu  10 2 3 4 5 1 1 0 7 9\ncpu0 2\n')
            (p / 'pressure').mkdir()
            (p / 'pressure/memory').write_text(
                'some avg10=2.00 total=900001\nfull avg10=0.12 total=9000\n'
            )
            device = p / 'dev/block/root-disk'
            device.mkdir(parents=True)
            (device / 'stat').write_text('12 0 200 500 14 0 150 100 0 0 0\n')

            for idx, name in enumerate(('eth0', 'lo', 'br0'), 1):
                net = p / 'class/net' / name
                (net / 'statistics').mkdir(parents=True)
                (net / 'ifindex').write_text(str(idx))
                (net / 'statistics/rx_bytes').write_text('400')
                (net / 'statistics/tx_bytes').write_text('900')

                if name == 'eth0':
                    (net / 'device').mkdir()
            self.assertEqual(source['read_memory'](p), (4096, 1024))
            self.assertEqual(source['read_cpu'](p), (26, 17))
            self.assertEqual(source['read_pressure'](p), {'some': 900001, 'full': 9000})
            self.assertEqual(source['read_disk'](p, 'root-disk'), ('root-disk', 102400, 76800))
            self.assertEqual(source['read_network'](p), {1: (400, 900)})
            (p / 'meminfo').write_text('MemTotal: 100 kB')
            self.assertIsNone(source['optional'](source['read_memory'], p))
            self.assertIsNone(source['optional'](source['read_disk'], p, 'absent'))


if __name__ == '__main__':
    unittest.main()

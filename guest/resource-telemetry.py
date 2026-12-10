# SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
# SPDX-License-Identifier: MIT

"""Sample the WSL VM, the distro's root disk and its network devices as agent."""

import json
import os
from pathlib import Path
import select
import sys
import time


def read_cpu(proc):
    with (proc / 'stat').open() as counters:
        fields = counters.readline().split()

    if fields[0] != 'cpu' or len(fields) < 6:
        raise ValueError('Missing aggregate CPU counters')
    ticks = [int(value) for value in fields[1:9]]
    # guest and guest_nice beyond field 8 are already included in user/nice.
    idle = ticks[3] + ticks[4]

    return sum(ticks), sum(ticks) - idle


def read_memory(proc):
    values = {}

    for line in (proc / 'meminfo').read_text().splitlines():
        name, _, data = line.partition(':')

        if name in ('MemTotal', 'MemAvailable'):
            size, unit = data.split()

            if unit != 'kB':
                raise ValueError('Unexpected memory unit')
            values[name] = int(size) * 1024
    total, available = values['MemTotal'], values['MemAvailable']

    if not 0 <= available <= total or total == 0:
        raise ValueError('Invalid memory counters')

    return total, total - available


def read_pressure(proc):
    values = {}

    for line in (proc / 'pressure' / 'memory').read_text().splitlines():
        kind, *fields = line.split()

        for field in fields:
            if field.startswith('total='):
                values[kind] = int(field[6:])

    return values


def read_disk(sysfs, root_device):
    fields = (sysfs / 'dev' / 'block' / root_device / 'stat').read_text().split()

    # Linux block stat reports 512-byte sectors regardless of hardware sector size.
    return root_device, int(fields[2]) * 512, int(fields[6]) * 512


def read_network(sysfs):
    devices = {}

    for interface in (sysfs / 'class' / 'net').iterdir():
        # Count each virtual hardware NIC once, excluding loopback, tunnels,
        # bridges and their host-side veth interfaces to avoid double counting.
        if not (interface / 'device').exists():
            continue
        index = int((interface / 'ifindex').read_text())
        stats = interface / 'statistics'
        devices[index] = (
            int((stats / 'rx_bytes').read_text()),
            int((stats / 'tx_bytes').read_text()),
        )

    return devices or None


def optional(read, *args):
    try:
        return read(*args)
    except (OSError, ValueError, IndexError, KeyError):
        return None


def snapshot(proc=Path('/proc'), sysfs=Path('/sys')):
    root = os.stat('/').st_dev
    device = f'{os.major(root)}:{os.minor(root)}'

    return dict(
        Time=time.monotonic(),
        cpu=optional(read_cpu, proc),
        memory=optional(read_memory, proc),
        pressure=optional(read_pressure, proc) or {},
        disk=optional(read_disk, sysfs, device),
        network=optional(read_network, sysfs),
    )


def rate(current, previous, elapsed):
    if current is None or previous is None or current < previous:
        return None

    return (current - previous) / elapsed


def calculate(current, previous):
    out = dict.fromkeys(
        (
            'CpuPercent',
            'MemoryUsedPercent',
            'MemoryUsedBytes',
            'MemoryTotalBytes',
            'PsiSomePercent',
            'PsiFullPercent',
            'DiskRead',
            'DiskWrite',
            'NetRx',
            'NetTx',
        )
    )
    out['Time'] = current['Time']

    if current['memory']:
        total, used = current['memory']
        out.update(
            MemoryUsedPercent=used / total * 100, MemoryUsedBytes=used, MemoryTotalBytes=total
        )
    elapsed = current['Time'] - previous['Time'] if previous else 0

    # Long pauses and fresh streams have no meaningful one-second rate.
    if not 0 < elapsed <= 2.5:
        return out

    if current['cpu'] and previous['cpu']:
        total = current['cpu'][0] - previous['cpu'][0]
        busy = current['cpu'][1] - previous['cpu'][1]

        if total > 0 and 0 <= busy <= total:
            out['CpuPercent'] = busy / total * 100

    for key, name in (('PsiSomePercent', 'some'), ('PsiFullPercent', 'full')):
        micros = rate(current['pressure'].get(name), previous['pressure'].get(name), elapsed)

        if micros is not None:
            out[key] = min(100, micros / 10_000)

    if current['disk'] and previous['disk'] and current['disk'][0] == previous['disk'][0]:
        for i, key in enumerate(('DiskRead', 'DiskWrite'), 1):
            out[key] = rate(current['disk'][i], previous['disk'][i], elapsed)
    new, old = current['network'], previous['network']

    if new and old and new.keys() == old.keys():
        for i, key in enumerate(('NetRx', 'NetTx')):
            rates = [rate(pair[i], old[device][i], elapsed) for device, pair in new.items()]

            if None not in rates:
                out[key] = sum(rates)

    return out


def run():
    import pwd

    if os.getuid() == 0 or pwd.getpwuid(os.getuid()).pw_name != 'agent':
        raise SystemExit('Resource monitoring requires the Linux agent account.')
    previous = None

    while True:
        sample = snapshot()
        print(
            json.dumps(calculate(sample, previous), separators=(',', ':'), allow_nan=False),
            flush=True,
        )
        previous = sample
        # The Windows client owns stdin. Closing its pipe ends this monitor,
        # including after a crash. Never wait for another sample to observe EOF.
        delay = max(0, 1 + sample['Time'] - time.monotonic())

        if select.select([sys.stdin.buffer], [], [], delay)[0] and not os.read(0, 1):
            return


if __name__ == '__main__':
    try:
        run()
    except BrokenPipeError:
        pass

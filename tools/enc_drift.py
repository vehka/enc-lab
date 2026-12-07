#!/usr/bin/env python3
"""Encoder drift / bounce test for fates (and norns).

Reads the raw kernel input events of the rotary encoders, so it measures the
hardware + kernel driver, not matron's filtering or acceleration. Safe to run
while norns is running (matron does not keep the devices grabbed).

Usage:
  python3 enc_drift.py                     # live log, summary on Ctrl-C
  python3 enc_drift.py -d 60 -l idle.csv   # 60 s run, raw log to CSV
  python3 enc_drift.py -q                  # summary only

Suggested protocol (do each before and after a hardware change):
  1. idle:  hands off the unit, 60-120 s.  Any step here is true drift.
  2. count: turn each encoder exactly one full turn clockwise, then one full
            turn counter-clockwise, slowly.  net should be 0 and +/- should
            both equal detents x steps-per-detent.
  3. fast:  spin each encoder fast both ways.  Look at fast reversals.
"""

import argparse
import glob
import os
import select
import struct
import sys
import time

EV_FMT = 'llHHi'  # struct input_event: timeval (2 x long), type, code, value
EV_SIZE = struct.calcsize(EV_FMT)
EV_REL = 0x02


class Knob:
    def __init__(self, name):
        self.name = name
        self.plus = 0
        self.minus = 0
        self.reversals = 0
        self.fast_reversals = 0
        self.min_gap = None
        self.last_t = None
        self.last_dir = 0

    def step(self, t, value, bounce_s):
        gap = None if self.last_t is None else t - self.last_t
        d = 1 if value > 0 else -1
        if d > 0:
            self.plus += value
        else:
            self.minus += -value
        flag = ''
        if self.last_dir and d != self.last_dir:
            self.reversals += 1
            flag = 'REV'
            if gap is not None and gap < bounce_s:
                self.fast_reversals += 1
                flag = 'REV!'
        if gap is not None and (self.min_gap is None or gap < self.min_gap):
            self.min_gap = gap
        self.last_t = t
        self.last_dir = d
        return gap, flag


def find_knobs():
    paths = sorted(glob.glob('/dev/input/by-path/*knob*-event'))
    knobs = {}
    for p in paths:
        name = os.path.basename(p).split(':')[-1].replace('-event', '')
        knobs[name] = p
    return knobs


def main():
    ap = argparse.ArgumentParser(description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument('-d', '--duration', type=float, help='stop after N seconds')
    ap.add_argument('-l', '--log', help='write every step to this CSV file')
    ap.add_argument('-q', '--quiet', action='store_true', help='no live output')
    ap.add_argument('-b', '--bounce-ms', type=float, default=10.0,
                    help='a reversal faster than this counts as bounce (default 10)')
    args = ap.parse_args()

    paths = find_knobs()
    if not paths:
        sys.exit('no /dev/input/by-path/*knob*-event devices found')

    fds = {}
    knobs = {}
    for name, p in paths.items():
        try:
            fd = os.open(p, os.O_RDONLY | os.O_NONBLOCK)
        except PermissionError:
            sys.exit(f'cannot open {p}: run with sudo or add the user to the input group')
        fds[fd] = name
        knobs[name] = Knob(name)

    log = open(args.log, 'w') if args.log else None
    if log:
        log.write('time_s,knob,value,gap_ms,flag\n')

    bounce_s = args.bounce_ms / 1000.0
    start_wall = time.monotonic()
    t0 = None
    print(f'listening on {", ".join(sorted(knobs))}'
          + (f' for {args.duration:g} s' if args.duration else ', Ctrl-C to stop'),
          file=sys.stderr)

    try:
        while True:
            timeout = None
            if args.duration:
                timeout = args.duration - (time.monotonic() - start_wall)
                if timeout <= 0:
                    break
            ready, _, _ = select.select(list(fds), [], [], timeout)
            for fd in ready:
                data = os.read(fd, EV_SIZE * 64)
                for off in range(0, len(data) - EV_SIZE + 1, EV_SIZE):
                    sec, usec, etype, _code, value = struct.unpack_from(EV_FMT, data, off)
                    if etype != EV_REL or value == 0:
                        continue
                    t = sec + usec / 1e6
                    if t0 is None:
                        t0 = t
                    k = knobs[fds[fd]]
                    gap, flag = k.step(t, value, bounce_s)
                    gap_ms = '' if gap is None else f'{gap * 1000:.2f}'
                    if not args.quiet:
                        print(f'{t - t0:9.3f}  {k.name}  {value:+d}  '
                              f'gap {gap_ms or "-":>8} ms  {flag}')
                    if log:
                        log.write(f'{t - t0:.6f},{k.name},{value},{gap_ms},{flag}\n')
    except KeyboardInterrupt:
        pass
    finally:
        if log:
            log.close()

    elapsed = time.monotonic() - start_wall
    print(f'\nsummary ({elapsed:.1f} s, bounce threshold {args.bounce_ms:g} ms)')
    print(f'{"knob":6} {"+":>6} {"-":>6} {"net":>6} {"rev":>5} {"fast rev":>9} {"min gap ms":>11}')
    for name in sorted(knobs):
        k = knobs[name]
        mg = '-' if k.min_gap is None else f'{k.min_gap * 1000:.2f}'
        print(f'{name:6} {k.plus:6d} {k.minus:6d} {k.plus - k.minus:+6d} '
              f'{k.reversals:5d} {k.fast_reversals:9d} {mg:>11}')


if __name__ == '__main__':
    main()

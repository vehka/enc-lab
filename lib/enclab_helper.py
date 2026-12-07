#!/usr/bin/env python3
"""enc-lab kernel helper: rotary-encoder evdev events -> OSC for enc-lab.lua.

Reads every EV_REL event of the knob input devices (the hardware + kernel
driver layer, before matron's filtering) and sends it to matron as

  /enclab/ev     i:knob i:value i:sec i:usec      (realtime clock)
  /enclab/hello  i:n_knobs s:names i:pid s:mode   (every 2 s until pinged)
  /enclab/clock  s:realtime|monotonic             (after the first event)
  /enclab/pong   i:pid                            (answer to each ping)
  /enclab/bye    s:reason                         (on exit)

It receives on the same UDP socket (default 127.0.0.1:10112):

  /enclab/ping   heartbeat; exits after --timeout s without one
  /enclab/quit   exit now

Python 3.7+ (buster) and 3.9 (bullseye): standard library only, no 3.8+
syntax.

Usage:
  python3 enclab_helper.py                  # normal: started by enc-lab.lua
  python3 enclab_helper.py --stdout         # text output, for SSH debugging
  python3 enclab_helper.py --fake mixed     # synthetic events, no hardware
"""

import argparse
import glob
import os
import random
import re
import select
import signal
import socket
import struct
import sys
import time

EV_FMT = 'llHHi'  # struct input_event: timeval (2 x long), type, code, value
EV_SIZE = struct.calcsize(EV_FMT)
EV_REL = 0x02
FAKE_PATTERNS = ('clean', 'bounce', 'drift', 'mixed', 'silent')


# ---------------------------------------------------------------- OSC

def _osc_str(s):
    b = s.encode('utf-8') + b'\0'
    return b + b'\0' * (-len(b) % 4)


def osc_message(address, *args):
    tags = ','
    payload = b''
    for a in args:
        if isinstance(a, int):
            tags += 'i'
            payload += struct.pack('>i', a)
        elif isinstance(a, float):
            tags += 'f'
            payload += struct.pack('>f', a)
        else:
            tags += 's'
            payload += _osc_str(str(a))
    return _osc_str(address) + _osc_str(tags) + payload


def osc_parse(data):
    """Return (address, [args]) or (None, []) for anything unparseable."""
    try:
        end = data.index(b'\0')
        address = data[:end].decode('utf-8', 'replace')
        pos = end + 1 + (-(end + 1) % 4)
        if pos >= len(data) or data[pos:pos + 1] != b',':
            return address, []
        end = data.index(b'\0', pos)
        tags = data[pos + 1:end].decode('ascii', 'replace')
        pos = end + 1 + (-(end + 1) % 4)
        args = []
        for t in tags:
            if t == 'i':
                args.append(struct.unpack_from('>i', data, pos)[0])
                pos += 4
            elif t == 'f':
                args.append(struct.unpack_from('>f', data, pos)[0])
                pos += 4
            elif t == 's':
                end = data.index(b'\0', pos)
                args.append(data[pos:end].decode('utf-8', 'replace'))
                pos = end + 1 + (-(end + 1) % 4)
            else:
                break
        return address, args
    except (ValueError, struct.error):
        return None, []


# ---------------------------------------------------------------- knobs

def _knob_number(name, fallback):
    m = re.search(r'(\d+)\D*$', name)
    return int(m.group(1)) if m else fallback


def find_knobs():
    """Return a list of (number, name, device path), sorted by number."""
    found = []
    for p in sorted(glob.glob('/dev/input/by-path/*knob*-event')):
        name = os.path.basename(p).split(':')[-1].replace('-event', '')
        found.append((name, p))
    if not found:
        # fallback: rotary-encoder handlers listed by the kernel
        try:
            with open('/proc/bus/input/devices') as f:
                blocks = f.read().split('\n\n')
        except OSError:
            blocks = []
        for b in blocks:
            m_name = re.search(r'^N: Name="([^"]*)"', b, re.M)
            m_h = re.search(r'^H: Handlers=.*\b(event\d+)\b', b, re.M)
            m_phys = re.search(r'^S: Sysfs=(\S+)', b, re.M)
            if not (m_name and m_h):
                continue
            text = m_name.group(1) + ' ' + (m_phys.group(1) if m_phys else '')
            if 'rotary' in text or 'knob' in text or 'encoder' in text:
                found.append((m_name.group(1).replace(' ', '_'),
                              '/dev/input/' + m_h.group(1)))
    knobs = []
    for i, (name, path) in enumerate(found):
        knobs.append((_knob_number(name, i + 1), name, path))
    knobs.sort()
    # duplicate or missing numbers: fall back to discovery order
    if len(set(k[0] for k in knobs)) != len(knobs):
        knobs = [(i + 1, k[1], k[2]) for i, k in enumerate(knobs)]
    return knobs


# ---------------------------------------------------------------- pidfile

def _is_helper(pid):
    try:
        with open('/proc/%d/cmdline' % pid, 'rb') as f:
            return b'enclab_helper' in f.read()
    except OSError:
        return False


def take_pidfile(path):
    try:
        with open(path) as f:
            old = int(f.read().strip() or 0)
    except (OSError, ValueError):
        old = 0
    if old and old != os.getpid() and _is_helper(old):
        try:
            os.kill(old, signal.SIGTERM)
        except OSError:
            pass
        for _ in range(30):
            if not _is_helper(old):
                break
            time.sleep(0.05)
    with open(path, 'w') as f:
        f.write('%d\n' % os.getpid())


def drop_pidfile(path):
    try:
        with open(path) as f:
            if int(f.read().strip() or 0) == os.getpid():
                os.unlink(path)
    except (OSError, ValueError):
        pass


# ---------------------------------------------------------------- fake

class Fake:
    """Synthetic encoder events in realtime, for desktop/UI work and tests."""

    def __init__(self, pattern, n_knobs, seed=None):
        self.pattern = pattern
        self.n = n_knobs
        self.rng = random.Random(seed)
        self.queue = []  # (t, knob, value), sorted
        self.next_burst = time.time() + 1.0

    def _schedule(self, now):
        pat = self.pattern
        if pat == 'mixed':
            pat = self.rng.choice(('clean', 'clean', 'bounce', 'drift'))
        knob = self.rng.randint(1, self.n)
        d = self.rng.choice((1, -1))
        t = now
        ev = []
        if pat == 'clean':
            for _ in range(self.rng.randint(2, 10)):  # detents, 2 steps each
                t += self.rng.uniform(0.04, 0.15)
                ev.append((t, knob, d))
                t += self.rng.uniform(0.005, 0.02)
                ev.append((t, knob, d))
        elif pat == 'bounce':
            for _ in range(self.rng.randint(4, 12)):
                t += self.rng.uniform(0.01, 0.05)
                ev.append((t, knob, d))
                if self.rng.random() < 0.4:  # contact chatter
                    t += self.rng.uniform(0.0003, 0.004)
                    ev.append((t, knob, -d))
                    t += self.rng.uniform(0.0003, 0.004)
                    ev.append((t, knob, d))
        elif pat == 'drift':
            t += self.rng.uniform(0.0, 0.5)
            ev.append((t, knob, d))
        self.queue.extend(ev)
        self.queue.sort()
        self.next_burst = (ev[-1][0] if ev else now) + self.rng.uniform(0.5, 3.0)

    def timeout(self, now):
        if self.pattern == 'silent':
            return None
        nxt = self.queue[0][0] if self.queue else self.next_burst
        return max(0.0, nxt - now)

    def due(self, now):
        if self.pattern == 'silent':
            return []
        if not self.queue and now >= self.next_burst:
            self._schedule(now)
        out = []
        while self.queue and self.queue[0][0] <= now:
            out.append(self.queue.pop(0))
        return out


# ---------------------------------------------------------------- main

class Clock:
    """Detects the evdev clock from the first event; converts to realtime."""

    def __init__(self):
        self.name = None
        self.offset = 0.0

    def to_realtime(self, sec, usec):
        if self.name is None:
            t = sec + usec / 1e6
            rt = time.time()
            mono = time.clock_gettime(time.CLOCK_MONOTONIC)
            if abs(t - rt) <= abs(t - mono):
                self.name = 'realtime'
            else:
                self.name = 'monotonic'
                self.offset = rt - mono
        if self.name == 'realtime':
            return sec, usec
        total = int(round((sec + usec / 1e6 + self.offset) * 1e6))
        return total // 1000000, total % 1000000


def main():
    ap = argparse.ArgumentParser(description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument('--host', default='127.0.0.1', help='matron host (default 127.0.0.1)')
    ap.add_argument('--port', type=int, default=10111, help='matron OSC port (default 10111)')
    ap.add_argument('--listen', type=int, default=10112,
                    help='UDP port for ping/quit; also the source port (default 10112)')
    ap.add_argument('--timeout', type=float, default=5.0,
                    help='exit after this many seconds without /enclab/ping (default 5)')
    ap.add_argument('--grace', type=float, default=15.0,
                    help='startup time allowed before the first ping (default 15)')
    ap.add_argument('--pidfile', default='/tmp/enclab_helper.pid')
    ap.add_argument('--fake', choices=FAKE_PATTERNS, help='synthetic events, no hardware')
    ap.add_argument('--fake-knobs', type=int, default=4)
    ap.add_argument('--seed', type=int)
    ap.add_argument('--stdout', action='store_true',
                    help='print events as text instead of sending OSC; no heartbeat')
    ap.add_argument('--duration', type=float, help='stop after N seconds')
    args = ap.parse_args()

    if args.fake:
        knobs = [(i + 1, 'fake%d' % (i + 1), None) for i in range(args.fake_knobs)]
    else:
        knobs = find_knobs()
        if not knobs:
            sys.exit('enclab_helper: no knob input devices found')

    fds = {}
    for num, name, path in knobs:
        if path is None:
            continue
        try:
            fd = os.open(path, os.O_RDONLY | os.O_NONBLOCK)
        except OSError as e:
            sys.exit('enclab_helper: cannot open %s: %s' % (path, e))
        fds[fd] = num

    sock = None
    if not args.stdout:
        take_pidfile(args.pidfile)
        sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        sock.bind(('127.0.0.1' if args.host in ('127.0.0.1', 'localhost') else '0.0.0.0',
                   args.listen))
    dest = (args.host, args.port)

    def send(msg):
        try:
            sock.sendto(msg, dest)
        except OSError:
            pass  # matron not listening (yet); the heartbeat decides when to give up

    stop = {'reason': ''}

    def on_signal(signum, _frame):
        stop['reason'] = 'signal %d' % signum

    signal.signal(signal.SIGTERM, on_signal)
    signal.signal(signal.SIGINT, on_signal)
    signal.signal(signal.SIGHUP, signal.SIG_IGN)

    names = ' '.join(k[1] for k in knobs)
    mode = 'fake-' + args.fake if args.fake else 'evdev'
    hello = osc_message('/enclab/hello', len(knobs), names, os.getpid(), mode)
    clock = Clock()
    fake = Fake(args.fake, len(knobs), args.seed) if args.fake else None
    start = time.monotonic()
    last_ping = None
    next_hello = 0.0
    t0 = None

    if args.stdout:
        print('enclab_helper: %s (%s)' % (names, mode), file=sys.stderr)

    try:
        while not stop['reason']:
            now_m = time.monotonic()
            if args.duration and now_m - start >= args.duration:
                stop['reason'] = 'duration'
                break
            if sock is not None:
                if last_ping is None:
                    if now_m - start > args.grace:
                        stop['reason'] = 'no ping'
                        break
                    if now_m >= next_hello:
                        send(hello)
                        next_hello = now_m + 2.0
                elif now_m - last_ping > args.timeout:
                    stop['reason'] = 'ping timeout'
                    break

            timeout = 0.25
            if fake is not None:
                ft = fake.timeout(time.time())
                if ft is not None:
                    timeout = min(timeout, ft)
            rlist = list(fds) + ([sock] if sock is not None else [])
            ready, _, _ = select.select(rlist, [], [], timeout)

            events = []
            for r in ready:
                if r is sock:
                    data, _addr = sock.recvfrom(1024)
                    address, _a = osc_parse(data)
                    if address == '/enclab/ping':
                        if last_ping is None:
                            send(hello)  # make sure the script has our knob list
                        last_ping = time.monotonic()
                        send(osc_message('/enclab/pong', os.getpid()))
                    elif address == '/enclab/quit':
                        stop['reason'] = 'quit'
                    continue
                try:
                    data = os.read(r, EV_SIZE * 64)
                except OSError:
                    continue
                for off in range(0, len(data) - EV_SIZE + 1, EV_SIZE):
                    sec, usec, etype, _code, value = struct.unpack_from(EV_FMT, data, off)
                    if etype != EV_REL or value == 0:
                        continue
                    first = clock.name is None
                    sec, usec = clock.to_realtime(sec, usec)
                    if first and sock is not None:
                        send(osc_message('/enclab/clock', clock.name))
                    events.append((sec, usec, fds[r], value))
            if fake is not None:
                for t, knob, value in fake.due(time.time()):
                    total = int(round(t * 1e6))
                    events.append((total // 1000000, total % 1000000, knob, value))
            events.sort()

            for sec, usec, knob, value in events:
                if args.stdout:
                    t = sec + usec / 1e6
                    if t0 is None:
                        t0 = t
                    print('%10.6f  knob%d  %+d' % (t - t0, knob, value))
                    sys.stdout.flush()
                else:
                    send(osc_message('/enclab/ev', knob, value, sec, usec))
    finally:
        reason = stop['reason'] or 'error'
        if sock is not None:
            send(osc_message('/enclab/bye', reason))
            sock.close()
            drop_pidfile(args.pidfile)
        for fd in fds:
            os.close(fd)
        if args.stdout:
            print('enclab_helper: exit (%s)' % reason, file=sys.stderr)


if __name__ == '__main__':
    main()

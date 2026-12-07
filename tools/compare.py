#!/usr/bin/env python3
"""Compare two enc-lab sessions copied off the device (text table).

  scp -r we@fates.local:dust/data/enc-lab/sessions ./sessions
  python3 tools/compare.py sessions/<A-id> sessions/<B-id>
  python3 tools/compare.py --list sessions      # one line per session
  python3 tools/compare.py --show sessions/<id> # one session's table

The metrics match the on-device table and COMPARE pages (lib/compare.lua).
The headline is 'clean %': the share of real encoder steps (contact
transitions) in the fast spin that produced exactly one event. '+' means B is better, '-' worse.
Standard library only.
"""

import argparse
import os
import re
import sys


# ---------------------------------------------------------------- summary.lua

class LuaParser:
    """Parser for the `return {...}` files that lib/session.lua writes."""

    TOKEN = re.compile(r'''
        \s+|--[^\n]*|
        (?P<num>-?(?:\d+\.?\d*(?:[eE][-+]?\d+)?|\.\d+(?:[eE][-+]?\d+)?))|
        (?P<str>"(?:[^"\\]|\\.|\\\n)*")|
        (?P<name>[A-Za-z_]\w*)|
        (?P<sym>[{}\[\]=,;])
    ''', re.X | re.S)

    def __init__(self, text):
        self.tokens = []
        pos = 0
        while pos < len(text):
            m = self.TOKEN.match(text, pos)
            if not m:
                raise ValueError('cannot parse at %d: %r' % (pos, text[pos:pos + 20]))
            pos = m.end()
            for kind in ('num', 'str', 'name', 'sym'):
                if m.group(kind) is not None:
                    self.tokens.append((kind, m.group(kind)))
                    break
        self.i = 0

    def peek(self):
        return self.tokens[self.i] if self.i < len(self.tokens) else (None, None)

    def take(self, value=None):
        tok = self.peek()
        if value is not None and tok[1] != value:
            raise ValueError('expected %r, got %r' % (value, tok[1]))
        self.i += 1
        return tok

    @staticmethod
    def _string(s):
        s = s[1:-1]
        out, i = [], 0
        esc = {'n': '\n', 't': '\t', 'r': '\r', '\\': '\\', '"': '"', "'": "'",
               '\n': '\n', 'a': '\a', 'b': '\b', 'f': '\f', 'v': '\v'}
        while i < len(s):
            c = s[i]
            if c == '\\' and i + 1 < len(s):
                n = s[i + 1]
                if n.isdigit():
                    m = re.match(r'\d{1,3}', s[i + 1:])
                    out.append(chr(int(m.group(0))))
                    i += 1 + len(m.group(0))
                    continue
                out.append(esc.get(n, n))
                i += 2
            else:
                out.append(c)
                i += 1
        return ''.join(out)

    def value(self):
        kind, v = self.take()
        if kind == 'num':
            return float(v) if re.search(r'[.eE]', v) else int(v)
        if kind == 'str':
            return self._string(v)
        if kind == 'name':
            return {'true': True, 'false': False, 'nil': None}.get(v, v)
        if v == '{':
            return self.table()
        raise ValueError('unexpected %r' % v)

    def table(self):
        arr, d = [], {}
        while self.peek()[1] != '}':
            kind, v = self.peek()
            if v == '[':
                self.take('[')
                key = self.value()
                self.take(']')
                self.take('=')
                d[key] = self.value()
            elif kind == 'name' and self.tokens[self.i + 1][1] == '=':
                self.take()
                self.take('=')
                d[v] = self.value()
            else:
                arr.append(self.value())
            if self.peek()[1] in (',', ';'):
                self.take()
        self.take('}')
        if arr and not d:
            return arr
        for n, item in enumerate(arr):
            d[n + 1] = item
        return d

    def parse(self):
        self.take('return')
        return self.value()


CLICK_GAP_US = 2000  # metrics.thresholds.click_gap_ms


def click_metrics(events):
    """events: [(t_us, value)] of one knob -> click fields as lib/metrics.lua."""
    out = {'clicks': 0, 'clean': 0, 'bad_net': 0, 'worst': 0}
    burst = None
    last_t = None

    def close(b):
        out['clicks'] += 1
        out['clean'] += b[0] == 1
        out['bad_net'] += abs(b[1]) != 1
        out['worst'] = max(out['worst'], b[0])

    for t, v in events:
        if last_t is not None and t - last_t >= CLICK_GAP_US:
            close(burst)
            burst = None
        burst = [burst[0] + 1, burst[1] + v] if burst else [1, v]
        last_t = t
    if burst:
        close(burst)
    return out


def add_clicks_from_events(s, session_dir):
    """Format 1 summaries have no click metrics: compute them from events.csv."""
    path = os.path.join(session_dir, 'events.csv')
    if not os.path.exists(path):
        return
    ev = {}
    with open(path) as f:
        f.readline()
        for line in f:
            parts = line.strip().split(',')
            if len(parts) != 5:
                continue
            layer, phase, knob, value, t = parts
            ev.setdefault((layer, phase, int(knob)), []).append((int(t), int(value)))
    for tag, p in s['phases'].items():
        for layer, table_ in (p.get('layers') or {}).items():
            items = enumerate(table_, 1) if isinstance(table_, list) else table_.items()
            for k, m in items:
                if isinstance(m, dict) and 'clicks' not in m:
                    m.update(click_metrics(ev.get((layer, tag, k), [])))


def load_summary(session_dir):
    with open(os.path.join(session_dir, 'summary.lua')) as f:
        s = LuaParser(f.read()).parse()
    s.setdefault('meta', {})
    s.setdefault('phases', {})
    s.setdefault('order', [])
    if s['meta'].get('format', 1) < 2:
        add_clicks_from_events(s, session_dir)
    return s


# ---------------------------------------------------------------- metrics
# keep in step with lib/compare.lua

def knob_table(t, k):
    """Per-knob tables are Lua arrays when every knob is present."""
    if isinstance(t, list):
        return t[k - 1] if 0 < k <= len(t) else None
    if isinstance(t, dict):
        return t.get(k)
    return None


def layer_name(s):
    return 'kernel' if s['meta'].get('helper') else 'norns'


def knob_m(p, layer, k):
    return knob_table(p.get('layers', {}).get(layer), k)


def steps(m):
    return None if m is None else m.get('plus', 0) + m.get('minus', 0)


def phases(s, ident, k):
    out = []
    for tag in s['order']:
        p = s['phases'].get(tag)
        if p and p.get('id') == ident and p.get('knob') in (None, k):
            out.append(p)
    return out


def counted(s, k):
    return phases(s, 'cw', k) + phases(s, 'ccw', k)


def total(values):
    values = [v for v in values if v is not None]
    return sum(values) if values else None


def derived(p, k, name):
    d = knob_table(p.get('derived'), k)
    return None if d is None else d.get(name)


def clicks(s, ident, k):
    if not s['meta'].get('helper'):
        return None
    c = {'clicks': 0, 'clean': 0, 'events': 0, 'worst': 0}
    for p in phases(s, ident, k):
        m = knob_m(p, 'kernel', k)
        if m and m.get('clicks'):
            for f in ('clicks', 'clean', 'events'):
                c[f] += m.get(f, 0)
            c['worst'] = max(c['worst'], m.get('worst', 0))
    return c if c['clicks'] else None


def m_clean(s, k):
    c = clicks(s, 'fast', k)
    return c and c['clean'] / c['clicks'] * 100


def m_epc(s, k):
    c = clicks(s, 'fast', k)
    return c and c['events'] / c['clicks']


def m_worst(s, k):
    c = clicks(s, 'fast', k)
    return c and c['worst']


def m_clicks(s, k):
    c = clicks(s, 'fast', k)
    return c and c['clicks']


def m_lua_rate(s, k):
    n = dur = 0
    for p in phases(s, 'fast', k):
        m = knob_m(p, 'norns', k)
        if m:
            n += m.get('events', 0)
            dur += p.get('duration_s', 0)
    return n / dur if dur > 0 else None


def m_spd(s, k):
    vals = [derived(p, k, 'steps_per_detent') for p in counted(s, k)]
    vals = [v for v in vals if v is not None]
    return sum(vals) / len(vals) if vals else None


def m_spt(s, k):
    vals = [derived(p, k, 'steps_per_turn') for p in counted(s, k)]
    vals = [v for v in vals if v is not None]
    return sum(vals) / len(vals) if vals else None


def m_wrong(s, k):
    def get(p):
        w = derived(p, k, 'wrong_other')
        return derived(p, k, 'wrong') if w is None else w
    return total(get(p) for p in counted(s, k))


def layer_sum(s, ident, k, get):
    return total(None if knob_m(p, layer_name(s), k) is None else get(knob_m(p, layer_name(s), k))
                 for p in phases(s, ident, k))


def m_lat(s, k):
    vals = [derived(p, k, 'lat_p50') for p in counted(s, k)]
    vals = [v for v in vals if v is not None]
    return sum(vals) / len(vals) if vals else None


# (id, label, kind, fmt, info, help, get); kind: higher / closeness / zero / None (lower)
METRICS = [
    ('clean', 'clean %', 'higher', '%.0f', False,
     'fast spin: real steps that gave exactly one event', m_clean),
    ('epc', 'ev/step', None, '%.1f', False,
     'fast spin: kernel events per real step (1 is perfect)', m_epc),
    ('worst', 'worst', None, '%d', False, 'fast spin: most events in one real step', m_worst),
    ('clicks', 'steps', None, '%d', True,
     'fast spin: real steps (how much you spun, not a score)', m_clicks),
    ('lua_rate', 'Lua ev/s', None, '%.0f', False,
     'fast spin: enc() calls per second that scripts received', m_lua_rate),
    ('fcount', 'fcount err', 'zero', '%+d', False,
     'fast count: steps minus turns x slow steps/turn',
     lambda s, k: total(derived(p, k, 'error') for p in phases(s, 'fcount', k))),
    ('spt', 'st/turn', None, '%.1f', True, 'slow turns: steps per full turn', m_spt),
    ('spd', 'st/det', 'closeness', None, False, 'older sessions: steps per counted detent', m_spd),
    ('count_err', 'ccw-cw', 'zero', '%+d', False, 'slow turns: ccw steps minus cw steps',
     lambda s, k: total(derived(p, k, 'error') for p in counted(s, k))),
    ('wrong', 'wrong dir', None, '%d', False, 'slow turns: wrong-direction steps mid-turn', m_wrong),
    ('idle', 'idle st', None, '%d', False, 'idle: steps with hands off',
     lambda s, k: layer_sum(s, 'idle', k, steps)),
    ('touch', 'touch st', None, '%d', False, 'touch: steps while wiggling without turning',
     lambda s, k: layer_sum(s, 'touch', k, steps)),
    ('slow_rev', 'slow rev', None, '%d', False, 'slow turn: reversals not after a pause',
     lambda s, k: layer_sum(s, 'slow', k, lambda m: m.get('rev', 0) - m.get('paused_rev', 0))),
    ('tap', 'tap st', None, '%d', False, 'tap: steps from tapping the case',
     lambda s, k: layer_sum(s, 'tap', k, steps)),
    ('lat', 'lat us', None, '%.0f', True, 'slow turns: kernel to Lua latency, p50', m_lat),
]


def badness(kind, v):
    if kind == 'higher':
        return -v
    if kind == 'closeness':
        return abs(v - round(v))
    if kind == 'zero':
        return abs(v)
    return v


def fmt(v, kind, f, signed=False):
    if v is None:
        return '-'
    if kind == 'closeness' and not signed:
        return '%d' % round(v) if abs(v - round(v)) < 0.005 else '%.2f' % v
    f = f or '%.2f'
    if signed and '+' not in f:
        f = '%+' + f[1:]
    if 'd' in f:
        v = int(round(v))
    return f % v


def n_knobs(*sessions):
    return max(s['meta'].get('n_knobs', 0) for s in sessions)


def rows(a, b):
    out = []
    for k in range(1, n_knobs(a, b) + 1):
        for ident, label, kind, f, info, _help, get in METRICS:
            va, vb = get(a, k), get(b, k)
            if va is None and vb is None:
                continue
            mark, delta = '', None
            if va is not None and vb is not None:
                delta = vb - va
                if not info:
                    ba, bb = badness(kind, va), badness(kind, vb)
                    mark = '=' if abs(bb - ba) < 1e-9 else ('+' if bb < ba else '-')
            out.append((k, label, fmt(va, kind, f), fmt(vb, kind, f),
                        '' if delta is None else fmt(delta, kind, f, True), mark))
    return out


def table(s):
    n = n_knobs(s)
    out = []
    for ident, label, kind, f, info, help_, get in METRICS:
        vals = [get(s, k) for k in range(1, n + 1)]
        if any(v is not None for v in vals):
            out.append((label, [fmt(v, kind, f) for v in vals], help_))
    return n, out


def describe(path, s):
    m = s['meta']
    return '%s  [%s, %s %s, %s, helper %s, bounce %s ms]' % (
        os.path.basename(path.rstrip('/')), m.get('status', '?'), m.get('hostname', '?'),
        m.get('version', '?'), m.get('protocol', '?'),
        m.get('helper_mode') or ('on' if m.get('helper') else 'off'),
        m.get('bounce_ms', '?'))


def verdicts(s):
    out = []
    for tag in s['order']:
        p = s['phases'].get(tag, {})
        v = p.get('verdict', {})
        lines = v.get('lines', [])
        out.append('  %-8s %-5s %s' % (tag, str(v.get('level', '')).upper(),
                                       ' | '.join(lines)))
    return out


def main():
    ap = argparse.ArgumentParser(description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument('a', help='session dir A (before), or the sessions dir with --list')
    ap.add_argument('b', nargs='?', help='session dir B (after)')
    ap.add_argument('--list', action='store_true', help='list the sessions in a directory')
    ap.add_argument('--show', action='store_true',
                    help='one session: key numbers per encoder, and the verdicts')
    ap.add_argument('-v', '--verdicts', action='store_true', help='also print per-phase verdicts')
    args = ap.parse_args()

    if args.list:
        for name in sorted(os.listdir(args.a), reverse=True):
            d = os.path.join(args.a, name)
            if os.path.exists(os.path.join(d, 'summary.lua')):
                print(describe(d, load_summary(d)))
        return
    if args.show:
        s = load_summary(args.a)
        print(describe(args.a, s))
        n, trows = table(s)
        print()
        print('%-10s' % '' + ''.join('%8s' % ('E%d' % k) for k in range(1, n + 1)))
        for label, vals, help_ in trows:
            print('%-10s' % label + ''.join('%8s' % v for v in vals) + '   ' + help_)
        print('\nverdicts:')
        print('\n'.join(verdicts(s)))
        return
    if not args.b:
        ap.error('need two session dirs (or --list / --show)')

    a, b = load_summary(args.a), load_summary(args.b)
    print('A ' + describe(args.a, a))
    print('B ' + describe(args.b, b))
    for label, s in (('A', a), ('B', b)):
        if s['meta'].get('status') != 'complete':
            print('note: %s is %s' % (label, s['meta'].get('status')))
    print()
    print('%-3s %-10s %8s %8s %8s  %s' % ('enc', 'metric', 'A', 'B', 'delta', ''))
    last = None
    for k, label, va, vb, delta, mark in rows(a, b):
        if last is not None and k != last:
            print()
        last = k
        print('E%-2d %-10s %8s %8s %8s  %s' % (k, label, va, vb, delta, mark))
    if args.verdicts:
        for label, s in (('A', a), ('B', b)):
            print('\nverdicts %s:' % label)
            print('\n'.join(verdicts(s)))


if __name__ == '__main__':
    sys.exit(main())

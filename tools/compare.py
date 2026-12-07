#!/usr/bin/env python3
"""Compare two enc-lab sessions copied off the device (text table).

  scp -r we@fates.local:dust/data/enc-lab/sessions ./sessions
  python3 tools/compare.py sessions/<A-id> sessions/<B-id>
  python3 tools/compare.py --list sessions      # one line per session

The rows match the on-device COMPARE page (lib/compare.lua): per encoder,
idle steps, touch steps, steps per detent, mid-turn wrong-direction steps,
slow-turn reversals, fast reversals, tap steps and matron drop rate.
'+' means B is better, '-' worse. Standard library only.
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


def load_summary(session_dir):
    with open(os.path.join(session_dir, 'summary.lua')) as f:
        s = LuaParser(f.read()).parse()
    s.setdefault('meta', {})
    s.setdefault('phases', {})
    s.setdefault('order', [])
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


def steps(p, layer, k):
    m = knob_table(p.get('layers', {}).get(layer), k)
    return None if m is None else m.get('plus', 0) + m.get('minus', 0)


def field(p, layer, k, name):
    m = knob_table(p.get('layers', {}).get(layer), k)
    return None if m is None else m.get(name)


def derived(p, k, name):
    d = knob_table(p.get('derived'), k)
    return None if d is None else d.get(name)


def sum_phases(s, pred, get):
    total, seen = 0, False
    for p in s['phases'].values():
        if pred(p):
            v = get(p)
            if v is not None:
                total += v
                seen = True
    return total if seen else None


def m_spd(s, k):
    vals = [derived(p, k, 'steps_per_detent') for p in s['phases'].values()
            if p.get('id') in ('cw', 'ccw') and p.get('knob') == k]
    vals = [v for v in vals if v is not None]
    return sum(vals) / len(vals) if vals else None


def m_wrong(s, k):
    def get(p):
        w = derived(p, k, 'wrong_other')
        return derived(p, k, 'wrong') if w is None else w
    return sum_phases(s, lambda p: p.get('id') in ('cw', 'ccw') and p.get('knob') == k, get)


def m_drop(s, k):
    if not s['meta'].get('helper'):
        return None
    ks = ns = 0
    for p in s['phases'].values():
        ks += steps(p, 'kernel', k) or 0
        ns += steps(p, 'norns', k) or 0
    return max(0, (ks - ns) / ks) * 100 if ks else None


METRICS = [
    ('idle st', None, lambda s, k: sum_phases(
        s, lambda p: p.get('id') == 'idle', lambda p: steps(p, layer_name(s), k))),
    ('touch st', None, lambda s, k: sum_phases(
        s, lambda p: p.get('id') == 'touch' and p.get('knob') == k,
        lambda p: steps(p, layer_name(s), k))),
    ('st/det', 'closeness', m_spd),
    ('wrong dir', None, m_wrong),
    ('slow rev', None, lambda s, k: sum_phases(
        s, lambda p: p.get('id') == 'slow' and p.get('knob') == k,
        lambda p: (field(p, layer_name(s), k, 'rev') or 0)
        - (field(p, layer_name(s), k, 'paused_rev') or 0))),
    ('fast rev', None, lambda s, k: sum_phases(
        s, lambda p: p.get('knob') == k, lambda p: field(p, layer_name(s), k, 'fast_rev'))),
    ('tap st', None, lambda s, k: sum_phases(
        s, lambda p: p.get('id') == 'tap', lambda p: steps(p, layer_name(s), k))),
    ('drop %', 'percent', m_drop),
]


def badness(kind, v):
    return abs(v - round(v)) if kind == 'closeness' else v


def fmt(v, kind):
    if v is None:
        return '-'
    if kind == 'percent':
        return '%.1f' % v
    if isinstance(v, float) and v != int(v):
        return '%.2f' % v
    return '%d' % v


def rows(a, b):
    n = max(a['meta'].get('n_knobs', 0), b['meta'].get('n_knobs', 0))
    out = []
    for k in range(1, n + 1):
        for label, kind, get in METRICS:
            va, vb = get(a, k), get(b, k)
            if va is None and vb is None:
                continue
            mark, delta = '', None
            if va is not None and vb is not None:
                delta = vb - va
                ba, bb = badness(kind, va), badness(kind, vb)
                mark = '=' if abs(bb - ba) < 1e-9 else ('+' if bb < ba else '-')
            out.append((k, label, fmt(va, kind), fmt(vb, kind),
                        '' if delta is None else ('%+.2f' % delta).rstrip('0').rstrip('.'),
                        mark))
    return out


def describe(path, s):
    m = s['meta']
    return '%s  [%s, %s %s, %s, helper %s, D=%s, bounce %s ms]' % (
        os.path.basename(path.rstrip('/')), m.get('status', '?'), m.get('hostname', '?'),
        m.get('version', '?'), m.get('protocol', '?'),
        m.get('helper_mode') or ('on' if m.get('helper') else 'off'),
        m.get('detents', '?'), m.get('bounce_ms', '?'))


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
    ap.add_argument('-v', '--verdicts', action='store_true', help='also print per-phase verdicts')
    args = ap.parse_args()

    if args.list:
        for name in sorted(os.listdir(args.a), reverse=True):
            d = os.path.join(args.a, name)
            if os.path.exists(os.path.join(d, 'summary.lua')):
                print(describe(d, load_summary(d)))
        return
    if not args.b:
        ap.error('need two session dirs (or --list)')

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

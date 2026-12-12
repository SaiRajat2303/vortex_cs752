#!/usr/bin/env python3
"""Check the RTL power-gating history (VX_pg_history) against the step-4 model.

Reads the per-launch `PGH:` lines of rtlsim logs and, per PG controller instance, replays
the history table in software: lookup (hit, confidence, mode), the N* choice from the
launch's idle-run record (with gating_model.evaluate / best_n, the bins being exact for
every candidate), and the table update (confidence, replacement, LRU). Prints one line per
mismatch and a summary; exit status 1 if any launch disagrees.

Usage: check_pgh.py [--entries 8] [--theta 2] <log>...
"""
import argparse
import os
import re
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import gating_model as gm  # noqa: E402

EDGES = [0, 8, 16, 32, 64, 128, 256, 512, 1024, 2048, 4096, 8192, 16384]  # bin j = (EDGES[j], EDGES[j+1]]
NEVER_IDX = len(gm.CANDIDATES) - 1


class BinnedLaunch:
    """A launch-unit record whose mid windows are known per candidate edge only."""

    def __init__(self, rec):
        self.cycles = rec['cycles']
        self.used = rec['used'] == 1
        self.lead = rec['lead']
        self.tail = rec['tail']
        self.cnt = rec['cnt']
        self.sum = rec['sum']

    def mid_over(self, n):
        j = EDGES.index(n)            # every finite candidate is a bin edge
        c, s = sum(self.cnt[j:]), sum(self.sum[j:])
        return c, s - n * c


def parse(path):
    pat = re.compile(r'PGH: (\S+) (.*)$')
    for line in open(path, errors='replace'):
        m = pat.search(line)
        if not m:
            continue
        rec = {'inst': m.group(1), 'file': os.path.basename(path)}
        for kv in m.group(2).split():
            k, v = kv.split('=', 1)
            if k in ('cnt', 'sum'):
                rec[k] = [int(x) for x in v.split(',')]
            elif k == 'entry':
                rec[k] = int(v, 16)
            elif k == 'mode':
                rec[k] = v
            else:
                rec[k] = int(v)
        yield rec


def model_nn(rec):
    lu = BinnedLaunch(rec)
    P = {'leak': 1.0, 'T': 1.0, 'etrans': float(rec['bet'])}
    n = gm.best_n([(lu, 'u', None)], P, rec['stall'], lambda u, L: 0, lambda L: 0,
                  rec['cap'] / 100.0, lambda n: n != 0)
    return gm.bucket(n)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--entries', type=int, default=8)
    ap.add_argument('--theta', type=int, default=2)
    ap.add_argument('logs', nargs='+')
    a = ap.parse_args()

    tables = {}     # (file, inst) -> list of [entry, n_idx, conf], most recent first
    total = bad = skipped = 0
    for path in a.logs:
        for r in parse(path):
            total += 1
            key = (r['file'], r['inst'])
            tbl = tables.setdefault(key, [])
            ent = next((e for e in tbl if e[0] == r['entry']), None)
            exp = {'hit': int(ent is not None), 'conf': ent[2] if ent else 0}
            trusted = ent is not None and ent[2] >= a.theta
            exp['mode'] = ('stay' if ent[1] == 0 else 'hist') if trusted else 'fallback'
            exp['n_used'] = ent[1] if exp['mode'] == 'hist' else 15
            if ent is not None:
                tbl.remove(ent)
                tbl.insert(0, ent)
            if r['sat']:
                skipped += 1
                nn = r['nn']        # the record is clipped; follow the RTL's choice
            else:
                nn = model_nn(r)
            exp['nn'] = nn
            if ent is None:
                exp['repl'], exp['new_conf'] = 1, 1
                if len(tbl) >= a.entries:
                    tbl.pop()
                tbl.insert(0, [r['entry'], nn, 1])
            elif abs(nn - ent[1]) <= 1:
                ent[2] = min(3, ent[2] + 1)
                exp['repl'], exp['new_conf'] = 0, ent[2]
            else:
                ent[2] -= 1
                exp['repl'] = int(ent[2] <= 0)
                if ent[2] <= 0:
                    ent[1], ent[2] = nn, 1
                exp['new_conf'] = ent[2]
            diffs = [f'{k}: rtl={r[k]} model={v}' for k, v in exp.items() if r[k] != v]
            if diffs:
                bad += 1
                print(f"MISMATCH {r['file']} {r['inst']} epoch={r['epoch']}: " + '; '.join(diffs))
    print(f'checked {total} launches, {bad} mismatches, {skipped} with saturated counters')
    return 1 if bad else 0


if __name__ == '__main__':
    sys.exit(main())

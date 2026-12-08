#!/usr/bin/env python3
"""Floorplan the buried macrocells of an XC95144XL fit.

Every function block of the CPLD has 54 inputs. cpldfit fills blocks up to
that limit and then fails with "Function block FBn was too congested to route
successfully", although a placement with fewer inputs per block exists. This
script finds one and prints it as UCF constraints.

It reads a fitter report (RAMSEY.rpt, also the report of a failed fit), takes
the inputs of every macrocell from the function block tables, and moves the
buried macrocells between function blocks until no block needs more than
MAX_INPUTS inputs. Macrocells that drive a pin stay where their pin is.

    floorplan.py RAMSEY.rpt [MAX_INPUTS [SEED [MAX_PTERMS [HARD_INPUTS]]]]
    floorplan.py RAMSEY.rpt count

    MAX_INPUTS  inputs per function block to aim for (default 47)
    SEED        random seed, the same seed gives the same result (default 1)
    MAX_PTERMS  product terms per function block to aim for (default 68);
                a block whose pin macrocells need more gets a little extra
    HARD_INPUTS inputs per function block that no block may exceed (default
                52). A block whose pin macrocells need nearly that many gets
                fewer macrocells instead.
    count       only print how many macrocells the report lists. The report
                of a failed fit can lack the ones the fitter did not place.

Output: one 'NET "name" LOC = "FBn";' line per buried macrocell on stdout, the
resulting inputs per function block on stderr. floorplan.sh runs the whole
procedure and tries several settings.
"""
import math
import random
import re
import sys

FBS = ['FB%d' % i for i in range(1, 9)]
MACROCELLS = 18
WIDE = 10       # product terms from which a function counts as wide
WIDE_COST = 150


def parse(path):
    """Return {signal: dict(fb, pin, pts, ins)} from the function block tables."""
    sig = {}
    fb = None
    mode = None
    names = {}
    for line in open(path, errors='replace'):
        line = line.strip('\r\n\x0c')
        m = re.match(r'^\*+ (FB\d) +\*+', line)
        if m:
            fb, mode, names = m.group(1), 'cells', {}
            continue
        if fb is None:
            continue
        if line.startswith('***') and 'Equations' in line:
            break
        if line.startswith('Signals Used by Logic'):
            mode = 'inputs'
            continue
        t = line.split()
        if mode == 'cells' and len(t) >= 6 and re.match(r'FB\d_\d+$', t[5]) and t[0] != '(unused)':
            # the last column is the pin use: O or I/O for a macrocell that drives a pin
            sig[t[0]] = dict(fb=fb, pin=t[-1] in ('O', 'I/O'), pts=int(t[1]), ins=set())
        elif mode == 'inputs':
            for n, name in re.findall(r'(\d+): (\S+)', line):
                names[int(n)] = name
            if line.startswith('Signal '):
                mode = 'matrix'
        elif mode == 'matrix' and len(t) >= 3 and re.match(r'^[.X]+$', t[1]) and t[0] in sig:
            sig[t[0]]['ins'] = {names[i + 1] for i, c in enumerate(t[1]) if c == 'X'}
    return sig


def main():
    if len(sys.argv) < 2:
        sys.exit(__doc__)
    sig = parse(sys.argv[1])
    if not sig:
        sys.exit('no function block tables found in ' + sys.argv[1])
    if sys.argv[2:3] == ['count']:
        print(len(sig))
        return
    max_in = int(sys.argv[2]) if len(sys.argv) > 2 else 47
    rnd = random.Random(int(sys.argv[3]) if len(sys.argv) > 3 else 1)
    max_pt = int(sys.argv[4]) if len(sys.argv) > 4 else 68
    hard_in = int(sys.argv[5]) if len(sys.argv) > 5 else 52

    fixed = {n: s['fb'] for n, s in sig.items() if s['pin']}
    # product terms of the pin macrocells: a block cannot have fewer
    pin_pts = {f: sum(s['pts'] for s in sig.values() if s['pin'] and s['fb'] == f) for f in FBS}
    # nodes the fitter made up itself ($OpTx..., x_BUFR) get new names in every
    # run and cannot be constrained
    free = sorted(n for n, s in sig.items()
                  if not s['pin'] and not n.startswith('$') and not n.endswith('_BUFR'))

    def stats(where):
        ins = {f: set() for f in FBS}
        cells = dict.fromkeys(FBS, 0)
        pts = dict.fromkeys(FBS, 0)
        wide = dict.fromkeys(FBS, 0)
        for n, s in sig.items():
            f = fixed.get(n) or where.get(n) or s['fb']
            ins[f] |= s['ins']
            cells[f] += 1
            pts[f] += s['pts']
            wide[f] += s['pts'] >= WIDE
        return ins, cells, pts, wide

    def cost(where):
        ins, cells, pts, wide = stats(where)
        c = 0.0
        for f in FBS:
            n = len(ins[f])
            c += n * n * 0.01
            c += max(0, n - max_in) * 50
            c += max(0, n - hard_in) * 2000
            c += max(0, cells[f] - MACROCELLS) * 5000
            # a wide function borrows product terms from its neighbours; the
            # fitter does that more easily with a spare macrocell
            c += max(0, cells[f] - (MACROCELLS - min(wide[f], 2))) * WIDE_COST
            c += max(0, pts[f] - max(max_pt, pin_pts[f] + 6)) * 40
        return c

    # nodes that share most of their inputs move together
    friends = {}
    for a in free:
        fa = sig[a]['ins']
        friends[a] = [b for b in free if b != a and fa and sig[b]['ins']
                      and len(fa & sig[b]['ins']) * 2 >= min(len(fa), len(sig[b]['ins']))]

    best, best_cost = None, float('inf')
    for restart in range(6):
        # first the fitter's own placement, then random ones
        where = {n: (sig[n]['fb'] if restart == 0 else rnd.choice(FBS)) for n in free}
        cur = cost(where)
        temp = 40.0
        for _ in range(120000):
            new = dict(where)
            a = rnd.choice(free)
            r = rnd.random()
            if r < 0.4:
                new[a] = rnd.choice(FBS)
            elif r < 0.7:
                b = rnd.choice(free)
                new[a], new[b] = new[b], new[a]
            else:
                f = rnd.choice(FBS)
                new[a] = f
                for b in friends[a]:
                    if rnd.random() < 0.8:
                        new[b] = f
            c = cost(new)
            if c < cur or rnd.random() < math.exp((cur - c) / temp):
                where, cur = new, c
                if c < best_cost:
                    best, best_cost = dict(new), c
            temp = max(0.05, temp * 0.99994)

    ins, cells, pts, wide = stats(best)
    for f in FBS:
        print('# %s: %2d inputs, %2d macrocells, %2d product terms'
              % (f, len(ins[f]), cells[f], pts[f]), file=sys.stderr)
    for f in FBS:
        for n in free:
            if best[n] == f:
                print('NET "%s" LOC = "%s";' % (n, f))


if __name__ == '__main__':
    main()

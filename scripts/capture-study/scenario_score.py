"""Blind first-round review and paired timing summary. Do not publish raw input files."""
import argparse
import json
import math
import random
import statistics
from pathlib import Path

METHODS = 'ABC'


def read(path):
    return json.loads(Path(path).read_text())


def dataset(key, results, rounds, methods=METHODS):
    cases = read(key)
    records = [json.loads(line) for line in Path(results).read_text().splitlines()]
    if rounds == 1:
        records = [r for r in records if r['round'] == 1]
    index = {r['id']: r for r in cases}
    rows = {(r['id'], r['method'], r['round']): r for r in records}
    if not index or len(index) != len(cases) or len(rows) != len(records) or set(rows) != {
            (i, m, t) for i in index for m in methods for t in range(1, rounds + 1)}:
        raise ValueError("Missing or duplicate case, method or round")
    for i in index:
        if len({(rows[i, m, t]['inputMS'], rows[i, m, t]['evidence'])
                for m in methods for t in range(1, rounds + 1)}) != 1:
            raise ValueError("Unpaired input timing or availability")
    unique = sorted(set((i, rows[i, m, 1]['title']) for i in index for m in methods))
    random.Random(2212).shuffle(unique)
    return index, rows, unique


def votes(path, count):
    values = read(path)
    if len(values) != count or set(a[0] for a in values) != set(range(count)):
        raise ValueError("Incomplete review")
    if any(not (0 <= u <= i <= 1) or i not in (0, 1) or u not in (0, 1) for _, i, u in values):
        raise ValueError("Invalid review")
    return {idx: (i, u) for idx, i, u in values}


def distribution(ms):
    if not ms:
        return None, None
    return statistics.median(ms), sorted(ms)[math.ceil(.9*len(ms))-1]


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('key')
    parser.add_argument('results')
    action = parser.add_mutually_exclusive_group(required=True)
    action.add_argument('--blind', type=Path)
    action.add_argument('--votes', nargs=2)
    parser.add_argument('--rounds', type=int, default=3)
    parser.add_argument('--paired', action='store_true')
    args = parser.parse_args()
    methods = 'AD' if args.paired else METHODS
    n = 1 if args.blind else args.rounds
    cases, rows, unique = dataset(args.key, args.results, n, methods)
    if args.blind:
        items = [[k, cases[i]['goal'], title] for k, (i, title) in enumerate(unique)]
        args.blind.write_text(json.dumps(items, ensure_ascii=False, indent=1))
        return
    judges = [votes(p, len(unique)) for p in args.votes]
    accepted = {pair: [bool(pair[1]) and all(v[k][a] for v in judges) for a in range(2)]
                for k, pair in enumerate(unique)}
    for kind in ['url', 'screen', 'photo']:
        group = [i for i in cases if cases[i]['kind'] == kind]
        if not group:
            continue
        signal = [i for i in group if rows[i, 'A', 1]['evidence']]
        print(kind, 'total', len(group), 'signal', len(signal),
              'input', distribution([rows[i, 'A', 1]['inputMS'] for i in group]))
        if args.paired:
            for a, metric in enumerate(['intent', 'ready']):
                pairs = [(accepted[i, rows[i,'A',1]['title']][a],
                          accepted[i, rows[i,'D',1]['title']][a]) for i in group]
                print(metric, 'gained', pairs.count((False, True)), 'lost', pairs.count((True, False)))
        for m in methods:
            def hits(ids):
                return [sum(accepted[i, rows[i,m,1]['title']][a] for i in ids) for a in range(2)]
            def times(ids, full):
                return distribution([rows[i,m,t]['decisionMS'] + (rows[i,m,t]['inputMS'] if full else 0)
                                     for i in ids for t in range(1,n+1)])
            print(m, 'all', hits(group), 'with signal', hits(signal),
                  'nonempty', sum(bool(rows[i,m,1]['title']) for i in group),
                  'decision with signal', times(signal, False), 'full', times(group, True))


if __name__ == '__main__':
    main()

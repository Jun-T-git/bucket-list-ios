"""Run with cases.json and a JSONL produced by run.sh. Optionally output blind review file."""
import argparse
import json
import math
import random
import statistics
import unicodedata
from pathlib import Path


def normalize(s):
    return ''.join(c for c in unicodedata.normalize("NFKC", s).casefold() if c.isalnum())


def summarize(cases, rows, blind=None):
    assert len(cases) * 6 == len(rows)
    assert {(n, source, method) for n in cases for source in ('url', 'image') for method in 'ABC'} == {
        (r['id'], r['input'], r['method']) for r in rows}
    if blind:
        unique = sorted(set((r['id'], r['title']) for r in rows))
        random.Random(919).shuffle(unique)
        items = [dict(index=i, post=cases[n]['text'], title=title, example=cases[n]['example'])
                 for i, (n, title) in enumerate(unique)]
        Path(blind).write_text(json.dumps(items, ensure_ascii=False, indent=2))
    for source in ['url', 'image']:
        for method in 'ABC':
            subset = [r for r in rows if r['input'] == source and r['method'] == method]
            hit = sum(all(any(normalize(k) in normalize(r['title']) for k in terms)
                          for terms in cases[r['id']]['keys']) for r in subset)
            duration = [r['ms'] for r in subset]
            total = sorted(r['ms'] + r['visionMS'] for r in subset)
            label = sum(r.get('intent') in cases[r['id']]['intents'] for r in subset)
            print(source, method, 'key', hit, 'nonempty', sum(bool(r['title']) for r in subset),
                  'intent', label if method != 'A' else '-', 'fallback',
                  sum(r['fallback'] for r in subset) if method != 'A' else '-',
                  'decision', statistics.median(duration), 'median', statistics.median(total),
                  'p90', total[math.ceil(len(total)*.9)-1])
    print('vision', statistics.median(r['visionMS'] for r in rows if r['input']=='image'))


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('cases', type=Path)
    parser.add_argument('results', type=Path)
    parser.add_argument('--blind')
    args = parser.parse_args()
    summarize({p['id']: p for p in json.loads(args.cases.read_text())},
              [json.loads(line) for line in args.results.read_text().splitlines()], args.blind)

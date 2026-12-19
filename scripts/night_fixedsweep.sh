#!/bin/bash
# NavCore: fixed-noise sweep on all 19 held-out sequences (predictions P54-P56 frozen in Notion first).
#   1  fixed 1.5 / 2.0 / 3.0 px, 10 seeds, on EuRoC (10), TUM-VI rooms 1-5 and corridors 1-4; runs that already exist
#      are reused (fixed 0.75 and 1.0 exist everywhere; 2.0 on TUM-VI; 1.5 on room1)
#   2  summary: every fixed value against the improved version, sign test across sequences, lost-track counts
# Usage:  nohup systemd-inhibit --what=sleep:idle --why="NavCore fixed sweep" bash scripts/night_fixedsweep.sh > ~/navcore_ws/results/night_fixedsweep.log 2>&1 &
set -u
WS=$HOME/navcore_ws; OV=$WS/src/open_vins; S=$OV/scripts; RES=$WS/results/t4d_euroc_dither; N=10; PY=$WS/.venv/bin/python
SEQS="MH_02_easy MH_03_medium MH_04_difficult MH_05_difficult V1_01_easy V1_02_medium V1_03_difficult V2_01_easy V2_02_medium V2_03_difficult dataset-room1_512_16 dataset-room2_512_16 dataset-room3_512_16 dataset-room4_512_16 dataset-room5_512_16 dataset-corridor1_512_16 dataset-corridor2_512_16 dataset-corridor3_512_16 dataset-corridor4_512_16"
echo "$(date +%T) fixed-noise sweep started"
while pgrep -f "run_t4d_euroc.sh|now_baselines2.sh|night_7nov.sh|night_6nov.sh" > /dev/null; do sleep 60; done
mountpoint -q /mnt/data || { echo "the data drive is not mounted at /mnt/data: stopping"; exit 1; }
[ "$(df --output=avail -BG / | tail -1 | tr -dc 0-9)" -ge 5 ] || { echo "less than 5 GB free on /: stopping"; exit 1; }
cd "$OV" || exit 1
for s in $SEQS; do
  bash "$S/run_t4d_euroc.sh" sweep $s $N fixed1.50 fixed2.00 fixed3.00 > "$WS/results/fixedsweep_$s.log" 2>&1 \
    && echo "$(date +%T) $s done" || echo "$(date +%T) $s stopped (see results/fixedsweep_$s.log)"
done
T4D_EUROC_RES=$RES "$PY" "$S/t4d_euroc_eval.py" summary > "$WS/results/t4d_real_summary.txt" 2>&1
RES=$RES SEQS="$SEQS" SUMMARY=$WS/results/t4d_real_summary.txt "$PY" - << 'PYEOF' > "$WS/results/t4d_fixedsweep_summary.txt" 2>&1
import glob, math, os, statistics as st
res, seqs = os.environ['RES'], os.environ['SEQS'].split()
G = 'g1t_b1.5_f0.75'
FIX = ['fixed0.75', 'fixed1.00', 'fixed1.50', 'fixed2.00', 'fixed3.00']
def runs(s, c):
    v = []
    for f in sorted(glob.glob(f'{res}/{s}/{c}/run[1-9]*/ate.txt')):
        try: v.append(float(open(f).read().split()[0]))
        except (OSError, ValueError, IndexError): pass
    return v
def lost(s, x): return x > (5.0 if 'corridor' in s else 1.0)
def sign_p(k, n):   # two-sided exact sign test
    t = sum(math.comb(n, i) for i in range(0, min(k, n - k) + 1)) / 2 ** n
    return min(1.0, 2 * t)
print('median position error (m), 10 seeds; L = lost track in at least one seed')
print(f'{"sequence":26s}' + ''.join(f'{c:>12s}' for c in FIX) + f'{"improved":>12s}')
med = {}
for s in seqs:
    row = f'{s:26s}'
    for c in FIX + [G]:
        v = runs(s, c)
        if len(v) < 10: row += f'{"(" + str(len(v)) + ")":>12s}'; continue
        med[(s, c)] = st.median(v)
        row += f'{med[(s, c)]:11.3f}{"L" if any(lost(s, x) for x in v) else " "}'
    print(row)
print('\nimproved version against each fixed value, across sequences:')
for c in FIX:
    pairs = [(med[(s, G)], med[(s, c)]) for s in seqs if (s, G) in med and (s, c) in med]
    n, k = len(pairs), sum(g < f for g, f in pairs)
    nl = sum(any(lost(s, x) for x in runs(s, c)) for s in seqs if (s, c) in med)
    print(f'  {c}: improved lower on {k} of {n} (sign test p {sign_p(k, n):.3g}); fixed lost track on {nl} sequence(s)')
nl = sum(any(lost(s, x) for x in runs(s, G)) for s in seqs if (s, G) in med)
print(f'  improved version lost track on {nl} sequence(s)')
import re   # frozen predictions, scored exactly as the evaluation prints them (paired by seed, Wilcoxon p < 0.05)
clear, cur = {c: [] for c in FIX}, None
for line in open(os.environ['SUMMARY']):
    m = re.match(r'== (\S+)', line)
    if m: cur = m.group(1); continue
    m = re.search(G + r' against (fixed[0-9.]+): median position ([+-][0-9.]+)%(\*?)', line)
    if m and cur in seqs and m.group(1) in clear and m.group(3) == '*' and float(m.group(2)) > 0:
        clear[m.group(1)].append(cur)
print('\nP54 (improved median lower on >= 13 of 19, against each of fixed 1.5 / 2.0 / 3.0):')
for c in ['fixed1.50', 'fixed2.00', 'fixed3.00']:
    k = sum(med[(s, G)] < med[(s, c)] for s in seqs if (s, G) in med and (s, c) in med)
    print(f'  {c}: {k} -> {"held" if k >= 13 else "FAILED"}')
print('P55 (no fixed value clearly better than the improved version on more than 4 of 19):')
for c in FIX:
    print(f'  {c}: clearly better on {len(clear[c])} {clear[c]} -> {"held" if len(clear[c]) <= 4 else "FAILED"}')
within = [s for s in seqs if (s, G) in med and all((s, c) in med for c in FIX)
          and med[(s, G)] <= 1.10 * min(med[(s, c)] for c in FIX)]
outside = [s for s in seqs if s not in within]
print(f'P56 (within 10% of the best fixed value for each sequence on >= 14 of 19): {len(within)} -> '
      f'{"held" if len(within) >= 14 else "FAILED"}; outside: {outside}')
PYEOF
awk '/^== /{s=$2} /g1t_b1.5_f0.75 against fixed/ {print s": "$0}' "$WS/results/t4d_real_summary.txt" > "$WS/results/t4d_fixedsweep_pairs.txt"
cp -a "$RES" /mnt/data/navcore_backup/ 2> /dev/null
echo "$(date +%T) finished; summary in results/t4d_fixedsweep_summary.txt"

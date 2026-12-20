#!/bin/bash
# NavCore: the fair baselines on all 19 held-out sequences (predictions P57-P59 frozen in Notion first). ~7.5 h.
#   robust Sage-Husa and Chang, settings read from the MH_01 calibration file; 10 seeds; then the scoring and a backup
# Usage:  nohup systemd-inhibit --what=sleep:idle --why="NavCore baselines held-out" bash scripts/night_baselines2.sh > ~/navcore_ws/results/night_baselines2.log 2>&1 &
set -u
WS=$HOME/navcore_ws; OV=$WS/src/open_vins; S=$OV/scripts; RES=$WS/results/t4d_euroc_dither; N=10; PY=$WS/.venv/bin/python
CAL=$RES/calibration_MH_01_easy.txt
SEQS="MH_02_easy MH_03_medium MH_04_difficult MH_05_difficult V1_01_easy V1_02_medium V1_03_difficult V2_01_easy V2_02_medium V2_03_difficult dataset-room1_512_16 dataset-room2_512_16 dataset-room3_512_16 dataset-room4_512_16 dataset-room5_512_16 dataset-corridor1_512_16 dataset-corridor2_512_16 dataset-corridor3_512_16 dataset-corridor4_512_16"
echo "$(date +%T) fair baselines, held-out, started"
while pgrep -f "run_t4d_euroc.sh|now_chang.sh|night_fixedsweep.sh" > /dev/null; do sleep 60; done
mountpoint -q /mnt/data || { echo "the data drive is not mounted at /mnt/data: stopping"; exit 1; }
[ "$(df --output=avail -BG / | tail -1 | tr -dc 0-9)" -ge 5 ] || { echo "less than 5 GB free on /: stopping"; exit 1; }
PR=$(awk '$1 == "rsh" {print $2}' "$CAL"); PC=$(awk '$1 == "chg" {print $2}' "$CAL")
[ -n "$PR" ] && [ -n "$PC" ] || { echo "calibration file has no rsh or chg line: stopping"; exit 1; }
echo "frozen settings: $PR, $PC"
cd "$OV" || exit 1
for s in $SEQS; do
  bash "$S/run_t4d_euroc.sh" sweep $s $N "$PR" "$PC" > "$WS/results/baselines2_$s.log" 2>&1 \
    && echo "$(date +%T) $s done" || echo "$(date +%T) $s stopped (see results/baselines2_$s.log)"
done
T4D_EUROC_RES=$RES "$PY" "$S/t4d_euroc_eval.py" summary > "$WS/results/t4d_real_summary.txt" 2>&1
RES=$RES SEQS="$SEQS" PR=$PR PC=$PC SUMMARY=$WS/results/t4d_real_summary.txt "$PY" - << 'PYEOF' > "$WS/results/t4d_baselines2_summary.txt" 2>&1
import glob, os, re, statistics as st
res, seqs, PR, PC = os.environ['RES'], os.environ['SEQS'].split(), os.environ['PR'], os.environ['PC']
G = 'g1t_b1.5_f0.75'
def runs(s, c):
    v = []
    for f in sorted(glob.glob(f'{res}/{s}/{c}/run[1-9]*/ate.txt')):
        try: v.append(float(open(f).read().split()[0]))
        except (OSError, ValueError, IndexError): pass
    return v
def lost(s, x): return x > (5.0 if 'corridor' in s else 1.0)
med = {(s, c): st.median(runs(s, c)) for s in seqs for c in (G, PR, PC) if len(runs(s, c)) >= 10}
print(f'median position error (m), 10 seeds; L = lost track in at least one seed\n{"sequence":26s}{"improved":>12s}{PR:>20s}{PC:>20s}')
for s in seqs:
    row = f'{s:26s}'
    for c, w in ((G, 12), (PR, 20), (PC, 20)):
        row += f'{med[(s, c)]:{w - 1}.3f}{"L" if any(lost(s, x) for x in runs(s, c)) else " "}' if (s, c) in med else f'{"(missing)":>{w}s}'
    print(row)
worse, cur = {PR: [], PC: []}, None
for line in open(os.environ['SUMMARY']):
    m = re.match(r'== (\S+)', line)
    if m: cur = m.group(1); continue
    m = re.search(G + r' against (\S+): median position ([+-][0-9.]+)%(\*?)', line)
    if m and cur in seqs and m.group(1) in worse and m.group(3) == '*' and float(m.group(2)) > 0:
        worse[m.group(1)].append(cur)
low = {c: sum(med[(s, G)] < med[(s, c)] for s in seqs if (s, G) in med and (s, c) in med) for c in (PR, PC)}
n = {c: sum((s, G) in med and (s, c) in med for s in seqs) for c in (PR, PC)}
print(f'\nP57 improved clearly worse than {PR} on {len(worse[PR])} {worse[PR]} -> {"held" if len(worse[PR]) <= 2 else "FAILED"}')
print(f'P58 improved clearly worse than {PC} on {len(worse[PC])} {worse[PC]} -> {"held" if len(worse[PC]) <= 4 else "FAILED"}')
print(f'P59 improved median lower than {PR} on {low[PR]} of {n[PR]}, than {PC} on {low[PC]} of {n[PC]} -> '
      f'{"held" if low[PR] >= 15 and low[PC] >= 11 else "FAILED"}')
for c in (PR, PC):
    print(f'lost track: {c} on {[s for s in seqs if (s, c) in med and any(lost(s, x) for x in runs(s, c))]}')
print(f'lost track: improved on {[s for s in seqs if (s, G) in med and any(lost(s, x) for x in runs(s, G))]}')
PYEOF
awk -v a="$PR" -v b="$PC" '/^== /{s=$2} index($0, "g1t_b1.5_f0.75 against " a ":") || index($0, "g1t_b1.5_f0.75 against " b ":") {print s": "$0}' \
  "$WS/results/t4d_real_summary.txt" > "$WS/results/t4d_baselines2_pairs.txt"
cp -a "$RES" /mnt/data/navcore_backup/ 2> /dev/null
echo "$(date +%T) finished; summary in results/t4d_baselines2_summary.txt (results backed up)"

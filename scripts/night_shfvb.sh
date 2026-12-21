#!/bin/bash
# NavCore: shuffled-boost control and VB baseline on all 19 held-out sequences (P60-P62 frozen in Notion first). ~7.5 h (estimate).
#   VB forgetting factor read from the MH_01 calibration file; 10 seeds; then the raw counts for scoring, and a backup
# Usage:  nohup systemd-inhibit --what=sleep:idle --why="NavCore shuffle and VB held-out" bash scripts/night_shfvb.sh > ~/navcore_ws/results/night_shfvb.log 2>&1 &
set -u
WS=$HOME/navcore_ws; OV=$WS/src/open_vins; S=$OV/scripts; RES=$WS/results/t4d_euroc_dither; N=10; PY=$WS/.venv/bin/python
CAL=$RES/calibration_MH_01_easy.txt
SEQS="MH_02_easy MH_03_medium MH_04_difficult MH_05_difficult V1_01_easy V1_02_medium V1_03_difficult V2_01_easy V2_02_medium V2_03_difficult dataset-room1_512_16 dataset-room2_512_16 dataset-room3_512_16 dataset-room4_512_16 dataset-room5_512_16 dataset-corridor1_512_16 dataset-corridor2_512_16 dataset-corridor3_512_16 dataset-corridor4_512_16"
echo "$(date +%T) shuffled control and VB, held-out, started"
while pgrep -f "run_t4d_euroc.sh|now_shfvb.sh|night_baselines2.sh" > /dev/null; do sleep 60; done
mountpoint -q /mnt/data || { echo "the data drive is not mounted at /mnt/data: stopping"; exit 1; }
[ "$(df --output=avail -BG / | tail -1 | tr -dc 0-9)" -ge 5 ] || { echo "less than 5 GB free on /: stopping"; exit 1; }
PS=shf_b1.5_f0.75; PV=$(awk '$1 == "vb" {print $2}' "$CAL")
[ -n "$PV" ] || { echo "calibration file has no vb line (run now_shfvb.sh first): stopping"; exit 1; }
echo "frozen settings: $PS, $PV"
cd "$OV" || exit 1
for s in $SEQS; do
  bash "$S/run_t4d_euroc.sh" sweep $s $N "$PS" "$PV" > "$WS/results/shfvb_$s.log" 2>&1 \
    && echo "$(date +%T) $s done" || echo "$(date +%T) $s stopped (see results/shfvb_$s.log)"
done
T4D_EUROC_RES=$RES "$PY" "$S/t4d_euroc_eval.py" summary > "$WS/results/t4d_real_summary.txt" 2>&1
RES=$RES SEQS="$SEQS" PS=$PS PV=$PV SUMMARY=$WS/results/t4d_real_summary.txt "$PY" - << 'PYEOF' > "$WS/results/t4d_shfvb_summary.txt" 2>&1
import glob, os, re, statistics as st
res, seqs, PS, PV = os.environ['RES'], os.environ['SEQS'].split(), os.environ['PS'], os.environ['PV']
G = 'g1t_b1.5_f0.75'
def runs(s, c):
    v = []
    for f in sorted(glob.glob(f'{res}/{s}/{c}/run[1-9]*/ate.txt')):
        try: v.append(float(open(f).read().split()[0]))
        except (OSError, ValueError, IndexError): pass
    return v
def lost(s, x): return x > (5.0 if 'corridor' in s else 1.0)
med = {(s, c): st.median(runs(s, c)) for s in seqs for c in (G, PS, PV) if len(runs(s, c)) >= 10}
print(f'median position error (m), 10 seeds; L = lost track in at least one seed\n{"sequence":26s}{"improved":>12s}{"shuffled":>20s}{PV:>20s}')
for s in seqs:
    row = f'{s:26s}'
    for c, w in ((G, 12), (PS, 20), (PV, 20)):
        row += f'{med[(s, c)]:{w - 1}.3f}{"L" if any(lost(s, x) for x in runs(s, c)) else " "}' if (s, c) in med else f'{"(missing)":>{w}s}'
    print(row)
worse, better, cur = {PS: [], PV: []}, {PS: [], PV: []}, None
for line in open(os.environ['SUMMARY']):
    m = re.match(r'== (\S+)', line)
    if m: cur = m.group(1); continue
    m = re.search(G + r' against (\S+): median position ([+-][0-9.]+)%(\*?)', line)
    if m and cur in seqs and m.group(1) in worse and m.group(3) == '*':
        (worse if float(m.group(2)) > 0 else better)[m.group(1)].append(cur)
for c, name in ((PS, 'shuffled control'), (PV, 'VB')):
    lower = [s for s in seqs if (s, G) in med and (s, c) in med and med[(s, G)] < med[(s, c)]]
    n = sum((s, G) in med and (s, c) in med for s in seqs)
    print(f'\nimproved vs {name} ({c}): median lower on {len(lower)} of {n}')
    print(f'   improved clearly worse (higher median, paired p < 0.05) on {len(worse[c])}: {worse[c]}')
    print(f'   improved clearly better (lower median, paired p < 0.05) on {len(better[c])}: {better[c]}')
    print(f'   {name} lost track on {[s for s in seqs if (s, c) in med and any(lost(s, x) for x in runs(s, c))]}')
print(f'\nimproved lost track on {[s for s in seqs if (s, G) in med and any(lost(s, x) for x in runs(s, G))]}')
PYEOF
awk -v a="$PS" -v b="$PV" '/^== /{s=$2} index($0, "g1t_b1.5_f0.75 against " a ":") || index($0, "g1t_b1.5_f0.75 against " b ":") {print s": "$0}' \
  "$WS/results/t4d_real_summary.txt" > "$WS/results/t4d_shfvb_pairs.txt"
cp -a "$RES" /mnt/data/navcore_backup/ 2> /dev/null
echo "$(date +%T) finished; summary in results/t4d_shfvb_summary.txt (results backed up)"

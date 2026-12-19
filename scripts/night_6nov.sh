#!/bin/bash
# NavCore overnight queue (6 Nov):
#   1  run_pertuned.sh: fixed noise tuned on TUM-VI room1, tested on rooms 2-5 and corridors 1-4 (P51-P52)   about 2 h
#   2  sensitivity of the improved version to its two settings (P53): multiplier 1.0 / 1.5 / 2.0 x floor
#      0.50 / 0.75 / 1.00 px on MH_04, V1_02, V2_03 and TUM-VI room3, 10 seeds (1.5 / 0.75 already exists)   about 4 h
#   3  summaries and backup
# Usage:  nohup systemd-inhibit --what=sleep:idle --why="NavCore night" bash scripts/night_6nov.sh > ~/navcore_ws/results/night_6nov.log 2>&1 &
set -u
WS=$HOME/navcore_ws; OV=$WS/src/open_vins; S=$OV/scripts; RES=$WS/results/t4d_euroc_dither; N=10; PY=$WS/.venv/bin/python
SENS="MH_04_difficult V1_02_medium V2_03_difficult dataset-room3_512_16"
GRID="g1t_b1.0_f0.50 g1t_b1.0_f0.75 g1t_b1.0_f1.00 g1t_b1.5_f0.50 g1t_b1.5_f1.00 g1t_b2.0_f0.50 g1t_b2.0_f0.75 g1t_b2.0_f1.00"
echo "$(date +%T) night queue started"
mountpoint -q /mnt/data || { echo "the data drive is not mounted at /mnt/data: stopping"; exit 1; }
bash "$S/run_pertuned.sh" > "$WS/results/pertuned.log" 2>&1; echo "$(date +%T) step 1 (per-dataset tuning) exit status $?"; tail -2 "$WS/results/pertuned.log"
cd "$OV" || exit 1
echo "$(date +%T) step 2: sensitivity grid"
for s in $SENS; do
  # shellcheck disable=SC2086
  bash "$S/run_t4d_euroc.sh" sweep $s $N $GRID > "$WS/results/sensitivity_$s.log" 2>&1 && echo "$(date +%T) $s done" || echo "$(date +%T) $s stopped (see results/sensitivity_$s.log)"
done
T4D_EUROC_RES=$RES "$PY" "$S/t4d_euroc_eval.py" summary > "$WS/results/t4d_real_summary.txt" 2>&1
awk '/^== /{s=$2} (s=="MH_04_difficult" || s=="V1_02_medium" || s=="V2_03_difficult" || s=="dataset-room3_512_16") && $1 ~ /^g1t_b/ && /runs \|/ {print s": "$0}' \
  "$WS/results/t4d_real_summary.txt" > "$WS/results/t4d_sensitivity_summary.txt"
cp -a "$RES" /mnt/data/navcore_backup/ 2> /dev/null
echo "$(date +%T) night queue finished (results backed up)"

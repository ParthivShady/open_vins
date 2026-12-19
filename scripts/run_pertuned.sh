#!/bin/bash
# NavCore: fixed noise tuned per dataset (predictions P51-P52 frozen in Notion first).
#   1  tune fixed noise on TUM-VI room1, 10 seeds: 0.75 / 1.0 (already run) and 1.5 / 2.0 px; same pick rule
#      (lowest median; within 2% the value closest to 1 px)
#   2  the chosen value on rooms 2-5 and corridors 1-4, 10 seeds (runs that already exist are reused)
#   3  summary: the improved version against this TUM-VI-tuned fixed noise
# Usage:  nohup systemd-inhibit --what=sleep:idle --why="NavCore per-dataset" bash scripts/run_pertuned.sh > ~/navcore_ws/results/pertuned.log 2>&1 &
set -u
WS=$HOME/navcore_ws; OV=$WS/src/open_vins; S=$OV/scripts; RES=$WS/results/t4d_euroc_dither; N=10; PY=$WS/.venv/bin/python
CAL=$RES/calibration_MH_01_easy.txt; TCAL=$RES/calibration_tumvi_room1.txt; R1=dataset-room1_512_16
TEST="dataset-room2_512_16 dataset-room3_512_16 dataset-room4_512_16 dataset-room5_512_16 dataset-corridor1_512_16 dataset-corridor2_512_16 dataset-corridor3_512_16 dataset-corridor4_512_16"
echo "$(date +%T) per-dataset tuning started"
while pgrep -f "run_t4d_euroc.sh|night_baselines.sh" > /dev/null; do sleep 60; done
mountpoint -q /mnt/data || { echo "the data drive is not mounted at /mnt/data: stopping"; exit 1; }
G=$(awk '$1 == "g1c" {print $2}' "$CAL"); B=${G#g1c_b}; B=${B%%_f*}; T="g1t_b${B}_f${G##*_f}"
cd "$OV" || exit 1
echo "$(date +%T) step 1: tuning on room1"
bash "$S/run_t4d_euroc.sh" sweep $R1 $N fixed0.75 fixed1.00 fixed1.50 fixed2.00 > "$WS/results/pertuned_calib.log" 2>&1 \
  || { echo "tuning stopped: see results/pertuned_calib.log"; exit 1; }
FT=$(T4D_EUROC_RES=$RES "$PY" "$S/t4d_euroc_eval.py" pick $R1 fixed 2>> "$WS/results/pertuned_calib.log") || { echo "no choice"; exit 1; }
echo "calibrated on $R1, $N runs each, $(date +%F)" > "$TCAL"; echo "fixed $FT" >> "$TCAL"
echo "TUM-VI-tuned fixed noise: $FT"; grep " -> " "$WS/results/pertuned_calib.log"
echo "$(date +%T) step 2: $FT on rooms 2-5 and corridors 1-4"
for s in $TEST; do
  bash "$S/run_t4d_euroc.sh" sweep $s $N "$FT" > "$WS/results/pertuned_$s.log" 2>&1 && echo "$(date +%T) $s done" || echo "$(date +%T) $s stopped"
done
T4D_EUROC_RES=$RES "$PY" "$S/t4d_euroc_eval.py" summary > "$WS/results/t4d_real_summary.txt" 2>&1
awk -v t="$T" -v f="$FT" '/^== /{s=$2} s ~ /dataset-(room[2-5]|corridor)/ && ($1 == t || $1 == f) && /runs \|/ {print s": "$0} s ~ /dataset-(room[2-5]|corridor)/ && index($0, t" against "f":") {print s": "$0}' \
  "$WS/results/t4d_real_summary.txt" > "$WS/results/t4d_pertuned_summary.txt"
cp -a "$RES" /mnt/data/navcore_backup/ 2> /dev/null
echo "$(date +%T) finished; summary in results/t4d_pertuned_summary.txt"

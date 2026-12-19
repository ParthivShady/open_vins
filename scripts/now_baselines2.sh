#!/bin/bash
# NavCore: fair versions of the two published baselines (audit 10 Nov): patch, build, controls, MH_01 calibration. ~70 min.
#   rhub_c<c>_f<s>  Huber, the weight replaces the chi-square gate (the gated version could not act)
#   rsh_b<b>_f<s>   Sage-Husa, median of the per-feature estimates (the mean version was inflated by outliers)
# Held-out runs come on a later night, after their predictions are frozen.
# Usage:  nohup systemd-inhibit --what=sleep:idle --why="NavCore baselines 2" bash scripts/now_baselines2.sh > ~/navcore_ws/results/baselines2.log 2>&1 &
set -u
WS=$HOME/navcore_ws; OV=$WS/src/open_vins; S=$OV/scripts; RES=$WS/results/t4d_euroc_dither; N=10; PY=$WS/.venv/bin/python
CAL=$RES/calibration_MH_01_easy.txt; C=$WS/results/t4d_euroc_ctrl_baselines2
echo "$(date +%T) fair baselines started"
while pgrep -f "run_t4d_euroc.sh|night_fixedsweep.sh" > /dev/null; do sleep 60; done
mountpoint -q /mnt/data || { echo "the data drive is not mounted at /mnt/data: stopping"; exit 1; }
cd "$OV" || exit 1
echo "$(date +%T) step 1: patch and build"
grep -q huber_keeps_gated ov_msckf/src/update/UpdaterMSCKF.cpp || python3 "$S/navcore_baselines2_patch.py" || { echo "patch failed: stopping"; exit 1; }
cd "$WS" && MAKEFLAGS="-j1" colcon build --packages-select ov_msckf --parallel-workers 1 --executor sequential > "$WS/results/baselines2_build.log" 2>&1 \
  || { echo "build failed: stopping (see results/baselines2_build.log)"; exit 1; }
cd "$OV"
echo "$(date +%T) step 2: controls on MH_04 (seed 1)"
rm -rf "$C"
for c in fixed0.75 g1c_b1.5_f0.75 g1t_b1.5_f0.75 iae_b0.95_f0.75 hub_c2.0_f0.75; do
  RES_ROOT=$C bash "$S/run_t4d_euroc.sh" one MH_04_difficult "$c" 1 > /dev/null || { echo "control run $c failed: stopping"; exit 1; }
  if cmp -s "$C/MH_04_difficult/$c/run1/state_estimate.txt" "$RES/MH_04_difficult/$c/run1/state_estimate.txt"; then echo "control PASS: $c unchanged"
  elif [ "$c" = hub_c2.0_f0.75 ]; then echo "control note: old gated Huber changed (stale-value fix); it is superseded, so this is not a failure"
  else echo "control FAIL: $c changed after the patch: stopping"; exit 1; fi
done
for c in rsh_b0.98_f0.75 rhub_c2.0_f0.75; do   # the runner itself checks that the new switches printed their lines
  RES_ROOT=$C bash "$S/run_t4d_euroc.sh" one MH_04_difficult "$c" 1 > "$C/$c.out" 2>&1 || { echo "control FAIL: $c"; cat "$C/$c.out"; exit 1; }
  L=$(zcat -f "$C/MH_04_difficult/$c/run1/run.log"* | grep -oE "IAE sigma [0-9.]+ px after [0-9]+ updates|Huber kept [0-9]+ gate-failing" | tail -1)
  echo "control PASS: $c on, reports: $L"
done
echo "$(date +%T) step 3: calibration on MH_01, $N seeds"
bash "$S/run_t4d_euroc.sh" sweep MH_01_easy $N rsh_b0.95_f0.75 rsh_b0.98_f0.75 rsh_b0.99_f0.75 rhub_c1.0_f0.75 rhub_c1.345_f0.75 rhub_c2.0_f0.75 \
  > "$WS/results/baselines2_calib.log" 2>&1 || { echo "calibration stopped: see results/baselines2_calib.log"; grep -E "FAIL|STOP" "$WS/results/baselines2_calib.log" | head -3; exit 1; }
PR=$(T4D_EUROC_RES=$RES "$PY" "$S/t4d_euroc_eval.py" pick MH_01_easy rsh 2>> "$WS/results/baselines2_calib.log") || { echo "no Sage-Husa choice"; exit 1; }
PH=$(T4D_EUROC_RES=$RES "$PY" "$S/t4d_euroc_eval.py" pick MH_01_easy rhub 2>> "$WS/results/baselines2_calib.log") || { echo "no Huber choice"; exit 1; }
grep -q "^rsh " "$CAL" || echo "rsh $PR" >> "$CAL"; grep -q "^rhub " "$CAL" || echo "rhub $PH" >> "$CAL"
echo "choices: $PR, $PH"; grep -E " -> " "$WS/results/baselines2_calib.log"
T4D_EUROC_RES=$RES "$PY" "$S/t4d_euroc_eval.py" summary > "$WS/results/t4d_real_summary.txt" 2>&1
awk '/^== /{s=$2} s=="MH_01_easy" && $1 ~ /^(fixed0.75|g1t_b1.5_f0.75|iae_b0.95_f0.75|hub_c2.0_f0.75|rsh_|rhub_)/ && /runs \|/' "$WS/results/t4d_real_summary.txt"
cp -a "$RES" /mnt/data/navcore_backup/ 2> /dev/null
echo "$(date +%T) fair baselines calibrated; safe to start the night sweep"

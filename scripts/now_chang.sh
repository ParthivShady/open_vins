#!/bin/bash
# NavCore: Chang (2014) robust update in place of the gate-free Huber: patch, build, controls, MH_01 calibration. ~50 min.
# Usage:  nohup systemd-inhibit --what=sleep:idle --why="NavCore Chang" bash scripts/now_chang.sh > ~/navcore_ws/results/chang.log 2>&1 &
set -u
WS=$HOME/navcore_ws; OV=$WS/src/open_vins; S=$OV/scripts; RES=$WS/results/t4d_euroc_dither; N=10; PY=$WS/.venv/bin/python
CAL=$RES/calibration_MH_01_easy.txt; C=$WS/results/t4d_euroc_ctrl_chang; C2=$WS/results/t4d_euroc_ctrl_baselines2
echo "$(date +%T) Chang baseline started"
while pgrep -f "run_t4d_euroc.sh|night_fixedsweep.sh|now_baselines2.sh" > /dev/null; do sleep 60; done
mountpoint -q /mnt/data || { echo "the data drive is not mounted at /mnt/data: stopping"; exit 1; }
cd "$OV" || exit 1
echo "$(date +%T) step 1: patch and build"
grep -q chang_on ov_msckf/src/update/UpdaterMSCKF.cpp || python3 "$S/navcore_chang_patch.py" || { echo "patch failed: stopping"; exit 1; }
cd "$WS" && MAKEFLAGS="-j1" colcon build --packages-select ov_msckf --parallel-workers 1 --executor sequential > "$WS/results/chang_build.log" 2>&1 \
  || { echo "build failed: stopping (see results/chang_build.log)"; exit 1; }
cd "$OV"
echo "$(date +%T) step 2: controls on MH_04 (seed 1)"
rm -rf "$C"
for c in fixed0.75 g1t_b1.5_f0.75 rsh_b0.98_f0.75 rhub_c2.0_f0.75; do
  ref=$RES/MH_04_difficult/$c/run1/state_estimate.txt; [ -f "$ref" ] || ref=$C2/MH_04_difficult/$c/run1/state_estimate.txt
  RES_ROOT=$C bash "$S/run_t4d_euroc.sh" one MH_04_difficult "$c" 1 > /dev/null || { echo "control run $c failed: stopping"; exit 1; }
  if cmp -s "$C/MH_04_difficult/$c/run1/state_estimate.txt" "$ref"; then echo "control PASS: $c unchanged"
  else echo "control FAIL: $c changed after the patch: stopping"; exit 1; fi
done
RES_ROOT=$C bash "$S/run_t4d_euroc.sh" one MH_04_difficult chg_m1.0_f0.75 1 > "$C/chg.out" 2>&1 || { echo "control FAIL: Chang run"; cat "$C/chg.out"; exit 1; }
echo "control PASS: Chang on, reports: $(zcat -f "$C/MH_04_difficult/chg_m1.0_f0.75/run1/run.log"* | grep -oE "Chang inflated [0-9]+ features" | tail -1)"
echo "$(date +%T) step 3: calibration on MH_01, $N seeds"
bash "$S/run_t4d_euroc.sh" sweep MH_01_easy $N chg_m1.0_f0.75 chg_m1.5_f0.75 chg_m2.0_f0.75 > "$WS/results/chang_calib.log" 2>&1 \
  || { echo "calibration stopped: see results/chang_calib.log"; grep -E "FAIL|STOP" "$WS/results/chang_calib.log" | head -3; exit 1; }
PC=$(T4D_EUROC_RES=$RES "$PY" "$S/t4d_euroc_eval.py" pick MH_01_easy chg 2>> "$WS/results/chang_calib.log") || { echo "no Chang choice"; exit 1; }
grep -q "^chg " "$CAL" || echo "chg $PC" >> "$CAL"
echo "choice: $PC"; grep -E " -> " "$WS/results/chang_calib.log"
T4D_EUROC_RES=$RES "$PY" "$S/t4d_euroc_eval.py" summary > "$WS/results/t4d_real_summary.txt" 2>&1
awk '/^== /{s=$2} s=="MH_01_easy" && $1 ~ /^(fixed0.75|g1t_b1.5_f0.75|rsh_b0.98|chg_)/ && /runs \|/' "$WS/results/t4d_real_summary.txt"
for c in chg_m1.0_f0.75 chg_m1.5_f0.75 chg_m2.0_f0.75; do printf "%-15s worst 3 seeds (m): " $c; cat "$RES/MH_01_easy/$c"/run[1-9]*/ate.txt | awk '{print $1}' | sort -n | tail -3 | tr '\n' ' '; echo; done
cp -a "$RES" /mnt/data/navcore_backup/ 2> /dev/null
echo "$(date +%T) Chang calibrated; safe to start the night run"

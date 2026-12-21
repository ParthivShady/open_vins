#!/bin/bash
# NavCore: shuffled-boost control and variational Bayes baseline: patch, build, controls, MH_01 calibration. ~1 h (estimate).
# Usage:  nohup systemd-inhibit --what=sleep:idle --why="NavCore shuffle and VB" bash scripts/now_shfvb.sh > ~/navcore_ws/results/shfvb.log 2>&1 &
set -u
WS=$HOME/navcore_ws; OV=$WS/src/open_vins; S=$OV/scripts; RES=$WS/results/t4d_euroc_dither; N=10; PY=$WS/.venv/bin/python
CAL=$RES/calibration_MH_01_easy.txt; C=$WS/results/t4d_euroc_ctrl_shfvb; C2=$WS/results/t4d_euroc_ctrl_chang
echo "$(date +%T) shuffled control and VB baseline started"
while pgrep -f "run_t4d_euroc.sh|night_baselines2.sh|night_fixedsweep.sh" > /dev/null; do sleep 60; done
mountpoint -q /mnt/data || { echo "the data drive is not mounted at /mnt/data: stopping"; exit 1; }
[ "$(df --output=avail -BG / | tail -1 | tr -dc 0-9)" -ge 5 ] || { echo "less than 5 GB free on /: stopping"; exit 1; }
cd "$OV" || exit 1
echo "$(date +%T) step 1: patch and build"
grep -q g1c_shuffle_prepare ov_msckf/src/update/UpdaterMSCKF.cpp || python3 "$S/navcore_shfvb_patch.py" || { echo "patch failed: stopping"; exit 1; }
cd "$WS" && MAKEFLAGS="-j1" colcon build --packages-select ov_msckf --parallel-workers 1 --executor sequential > "$WS/results/shfvb_build.log" 2>&1 \
  || { echo "build failed: stopping (see results/shfvb_build.log)"; exit 1; }
cd "$OV"
echo "$(date +%T) step 2: controls on MH_04 (seed 1): existing modes must be unchanged byte for byte"
rm -rf "$C"
for c in fixed0.75 g1t_b1.5_f0.75 rsh_b0.98_f0.75 chg_m1.5_f0.75; do
  ref=$RES/MH_04_difficult/$c/run1/state_estimate.txt; [ -f "$ref" ] || ref=$C2/MH_04_difficult/$c/run1/state_estimate.txt
  [ -f "$ref" ] || { echo "no reference run for $c: stopping"; exit 1; }
  RES_ROOT=$C bash "$S/run_t4d_euroc.sh" one MH_04_difficult "$c" 1 > /dev/null || { echo "control run $c failed: stopping"; exit 1; }
  if cmp -s "$C/MH_04_difficult/$c/run1/state_estimate.txt" "$ref"; then echo "control PASS: $c unchanged"
  else echo "control FAIL: $c changed after the patch: stopping"; exit 1; fi
done
for c in shf_b1.5_f0.75 vb_r0.98_f0.75; do   # the new switches must be on, with the checks inside the runner passing
  RES_ROOT=$C bash "$S/run_t4d_euroc.sh" one MH_04_difficult "$c" 1 > "$C/$c.out" 2>&1 || { echo "control FAIL: $c run"; cat "$C/$c.out"; exit 1; }
done
echo "control PASS: shuffled control on, reports: $(zcat -f "$C/MH_04_difficult/shf_b1.5_f0.75/run1/run.log"* | grep -oE "shuffled boosts in [0-9]+ updates \([0-9]+ boosts reassigned\)" | tail -1)"
echo "control PASS: VB on, reports: $(zcat -f "$C/MH_04_difficult/vb_r0.98_f0.75/run1/run.log"* | grep -oE "VB sigma [0-9.]+ px after [0-9]+ updates" | tail -1)"
if cmp -s "$C/MH_04_difficult/shf_b1.5_f0.75/run1/state_estimate.txt" "$C/MH_04_difficult/g1t_b1.5_f0.75/run1/state_estimate.txt"; then
  echo "control FAIL: the shuffled control gave exactly the improved version's result, so the shuffle did nothing: stopping"; exit 1; fi
echo "$(date +%T) step 3: MH_01, $N seeds: VB calibration (forgetting 0.95 / 0.98 / 0.99) and the shuffled control"
bash "$S/run_t4d_euroc.sh" sweep MH_01_easy $N vb_r0.95_f0.75 vb_r0.98_f0.75 vb_r0.99_f0.75 shf_b1.5_f0.75 > "$WS/results/shfvb_calib.log" 2>&1 \
  || { echo "calibration stopped: see results/shfvb_calib.log"; grep -E "FAIL|STOP" "$WS/results/shfvb_calib.log" | head -3; exit 1; }
PV=$(T4D_EUROC_RES=$RES "$PY" "$S/t4d_euroc_eval.py" pick MH_01_easy vb 2>> "$WS/results/shfvb_calib.log") || { echo "no VB choice"; exit 1; }
grep -q "^vb " "$CAL" || echo "vb $PV" >> "$CAL"
echo "choice: $PV (calibration file now says: $(awk '$1 == "vb" {print $2}' "$CAL"))"; grep -E " -> " "$WS/results/shfvb_calib.log"
T4D_EUROC_RES=$RES "$PY" "$S/t4d_euroc_eval.py" summary > "$WS/results/t4d_real_summary.txt" 2>&1
awk '/^== /{s=$2} s=="MH_01_easy" && $1 ~ /^(fixed0.75|g1t_b1.5_f0.75|rsh_b0.98|chg_m1.5|shf_|vb_)/ && /runs \|/' "$WS/results/t4d_real_summary.txt"
for c in vb_r0.95_f0.75 vb_r0.98_f0.75 vb_r0.99_f0.75 shf_b1.5_f0.75; do printf "%-15s worst 3 seeds (m): " $c; cat "$RES/MH_01_easy/$c"/run[1-9]*/ate.txt | awk '{print $1}' | sort -n | tail -3 | tr '\n' ' '; echo; done
printf "VB final sigma, MH_01 seed 1: "; for c in vb_r0.95_f0.75 vb_r0.98_f0.75 vb_r0.99_f0.75; do printf "%s %s  " $c "$(zcat -f "$RES/MH_01_easy/$c/run1/run.log"* | grep -oE "VB sigma [0-9.]+ px" | tail -1)"; done; echo
cp -a "$RES" /mnt/data/navcore_backup/ 2> /dev/null
echo "$(date +%T) shuffled control and VB ready; freeze P60-P62 in Notion before starting the night run"

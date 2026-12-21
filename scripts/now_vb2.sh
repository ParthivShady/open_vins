#!/bin/bash
# NavCore: VB gate variants (the first VB spiralled to its 0.25 px clamp on MH_01): patch, build, controls, MH_01
# calibration of both variants, choice by the usual rule. ~1.2 h (estimate). Run after now_shfvb.sh has finished.
# Usage:  nohup systemd-inhibit --what=sleep:idle --why="NavCore VB variants" bash scripts/now_vb2.sh > ~/navcore_ws/results/vb2.log 2>&1 &
set -u
WS=$HOME/navcore_ws; OV=$WS/src/open_vins; S=$OV/scripts; RES=$WS/results/t4d_euroc_dither; N=10; PY=$WS/.venv/bin/python
CAL=$RES/calibration_MH_01_easy.txt; C=$WS/results/t4d_euroc_ctrl_vb2; C1=$WS/results/t4d_euroc_ctrl_shfvb; C2=$WS/results/t4d_euroc_ctrl_chang
echo "$(date +%T) VB gate variants started"
while pgrep -f "run_t4d_euroc.sh|now_shfvb.sh|night_baselines2.sh|night_shfvb.sh" > /dev/null; do sleep 60; done
mountpoint -q /mnt/data || { echo "the data drive is not mounted at /mnt/data: stopping"; exit 1; }
[ "$(df --output=avail -BG / | tail -1 | tr -dc 0-9)" -ge 5 ] || { echo "less than 5 GB free on /: stopping"; exit 1; }
cd "$OV" || exit 1
echo "$(date +%T) step 1: patch and build"
grep -q vb_pregate ov_msckf/src/update/UpdaterMSCKF.cpp || python3 "$S/navcore_vb2_patch.py" || { echo "patch failed: stopping"; exit 1; }
cd "$WS" && MAKEFLAGS="-j1" colcon build --packages-select ov_msckf --parallel-workers 1 --executor sequential > "$WS/results/vb2_build.log" 2>&1 \
  || { echo "build failed: stopping (see results/vb2_build.log)"; exit 1; }
cd "$OV"
echo "$(date +%T) step 2: controls on MH_04 (seed 1): every existing mode, including this morning's, unchanged byte for byte"
rm -rf "$C"
for c in fixed0.75 g1t_b1.5_f0.75 rsh_b0.98_f0.75 chg_m1.5_f0.75 shf_b1.5_f0.75 vb_r0.98_f0.75; do
  ref=$RES/MH_04_difficult/$c/run1/state_estimate.txt; [ -f "$ref" ] || ref=$C1/MH_04_difficult/$c/run1/state_estimate.txt
  [ -f "$ref" ] || ref=$C2/MH_04_difficult/$c/run1/state_estimate.txt
  [ -f "$ref" ] || { echo "no reference run for $c: stopping"; exit 1; }
  RES_ROOT=$C bash "$S/run_t4d_euroc.sh" one MH_04_difficult "$c" 1 > /dev/null || { echo "control run $c failed: stopping"; exit 1; }
  if cmp -s "$C/MH_04_difficult/$c/run1/state_estimate.txt" "$ref"; then echo "control PASS: $c unchanged"
  else echo "control FAIL: $c changed after the patch: stopping"; exit 1; fi
done
for c in vbf_r0.98_f0.75 vbp_r0.98_f0.75; do
  RES_ROOT=$C bash "$S/run_t4d_euroc.sh" one MH_04_difficult "$c" 1 > "$C/$c.out" 2>&1 || { echo "control FAIL: $c run"; cat "$C/$c.out"; exit 1; }
  echo "control PASS: $c on, reports: $(zcat -f "$C/MH_04_difficult/$c/run1/run.log"* | grep -oE "VB sigma [0-9.]+ px after [0-9]+ updates" | tail -1)"
done
echo "$(date +%T) step 3: MH_01, $N seeds: both variants, forgetting 0.95 / 0.98 / 0.99"
bash "$S/run_t4d_euroc.sh" sweep MH_01_easy $N vbf_r0.95_f0.75 vbf_r0.98_f0.75 vbf_r0.99_f0.75 vbp_r0.95_f0.75 vbp_r0.98_f0.75 vbp_r0.99_f0.75 \
  > "$WS/results/vb2_calib.log" 2>&1 || { echo "calibration stopped: see results/vb2_calib.log"; grep -E "FAIL|STOP" "$WS/results/vb2_calib.log" | head -3; exit 1; }
PF=$(T4D_EUROC_RES=$RES "$PY" "$S/t4d_euroc_eval.py" pick MH_01_easy vbf 2>> "$WS/results/vb2_calib.log") || { echo "no vbf choice"; exit 1; }
PP=$(T4D_EUROC_RES=$RES "$PY" "$S/t4d_euroc_eval.py" pick MH_01_easy vbp 2>> "$WS/results/vb2_calib.log") || { echo "no vbp choice"; exit 1; }
grep -E " -> " "$WS/results/vb2_calib.log"
# variant: the lower MH_01 median of the two choices; within 2%, the fixed-gate variant (rule written 21 Dec before any run)
PV=$(RES=$RES PF=$PF PP=$PP "$PY" - << 'PYEOF'
import glob, os, statistics as st
res, pf, pp = os.environ['RES'], os.environ['PF'], os.environ['PP']
def med(c): return st.median(float(open(f).read().split()[0]) for f in glob.glob(f'{res}/MH_01_easy/{c}/run[1-9]*/ate.txt'))
mf, mp = med(pf), med(pp)
print(pp if mp < mf / 1.02 else pf)
PYEOF
) || { echo "variant choice failed"; exit 1; }
OLD=$(awk '$1 == "vb" {print $2}' "$CAL")
sed -i '/^vb /d' "$CAL" && echo "vb $PV" >> "$CAL"
echo "choice: $PV (replaces the after-gate choice '$OLD', which spiralled to its clamp; kept in the results for the record)"
T4D_EUROC_RES=$RES "$PY" "$S/t4d_euroc_eval.py" summary > "$WS/results/t4d_real_summary.txt" 2>&1
awk '/^== /{s=$2} s=="MH_01_easy" && $1 ~ /^(fixed0.75|g1t_b1.5_f0.75|rsh_b0.98|chg_m1.5|shf_|vb_|vbf_|vbp_)/ && /runs \|/' "$WS/results/t4d_real_summary.txt"
for c in vbf_r0.95_f0.75 vbf_r0.98_f0.75 vbf_r0.99_f0.75 vbp_r0.95_f0.75 vbp_r0.98_f0.75 vbp_r0.99_f0.75; do
  printf "%-16s worst 3 seeds (m): %s | final %s\n" $c "$(cat "$RES/MH_01_easy/$c"/run[1-9]*/ate.txt | awk '{print $1}' | sort -n | tail -3 | tr '\n' ' ')" \
    "$(zcat -f "$RES/MH_01_easy/$c/run1/run.log"* | grep -oE "VB sigma [0-9.]+ px" | tail -1)"
done
cp -a "$RES" /mnt/data/navcore_backup/ 2> /dev/null
echo "$(date +%T) VB variant chosen; freeze P60-P62 in Notion, then start the night run"

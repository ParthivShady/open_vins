#!/bin/bash
# NavCore T.4d real data: OpenVINS on EuRoC ROS2 bags.
# Default: the deterministic serial runner (ros2_serial_msckf reads the bag directly; no idle machine needed) with
# seeded IMU dither, seed = run number (results/t4d_euroc_dither). DITHER=0: undithered serial runs
# (results/t4d_euroc_serial). REALTIME=1: live subscriber + ros2 bag play (results/t4d_euroc).
# Usage:  run_t4d_euroc.sh one <seq> <config> <run> [rate]     one run
#         run_t4d_euroc.sh calib <seq> <N> [rate]               two-stage calibration on <seq> (MH data), resumable:
#             stage 1: fixed noise 0.75 / 1.0 / 1.5 px, pick by the rule in t4d_euroc_eval.py;
#             stage 2: G1c with that value as floor and excess multiplier 0.5 / 1.0 / 1.5, pick by the same rule;
#             the choices are written to calibration_<seq>.txt in the results folder
#         run_t4d_euroc.sh test <seq> <N> [rate]                held-out test with the frozen calibration (V sequences)
#         run_t4d_euroc.sh sweep <seq> <N> <config>...           runs 0..N of each listed configuration, then a summary
#   config: fixed<sigma> (e.g. fixed1.00) | g1c_b<beta>_f<sigma> (e.g. g1c_b1.0_f1.00)
#   Each configuration gets a logged check run 0 (gate logs; verifies the settings; left out of the statistics) and
#   unlogged runs 1..N. Serial: run 1 must match run 0 byte for byte (same seed; determinism check), or the batch stops.
#   bag: ~/euroc_data/<seq>_ros2      ground truth: ov_data/euroc_mav/<seq>.csv (EuRoC) or results/gt_tumvi/<seq>.csv
#   (TUM-VI, sequence names dataset-room<i>_512_16, run with OpenVINS's config/tum_vi)
#   start offset (serial runs): OpenVINS's own EuRoC script values for the hand-carried machine hall starts, MH_02 35 s,
#   MH_03 5 s, MH_04 10 s, MH_05 5 s; 0 s otherwise (MH_01 stays at 0 s, as calibrated). BAG_START=<s> overrides.
set -u
WS=$HOME/navcore_ws; OV=$WS/src/open_vins; S=$OV/scripts
# Serial runs are Monte Carlo runs with seeded IMU dither (seed = run number; run 0 repeats seed 1 with logging, so the
# determinism check still applies). DITHER=0 gives the undithered single run (results/t4d_euroc_serial).
if [ "${REALTIME:-0}" = 1 ]; then RES=$WS/results/t4d_euroc
elif [ "${DITHER:-1}" = 1 ]; then RES=$WS/results/t4d_euroc_dither
else RES=$WS/results/t4d_euroc_serial; fi
[ -n "${RES_ROOT:-}" ] && RES=$RES_ROOT   # a separate folder, e.g. for controls that must not touch real results
export T4D_EUROC_RES=$RES
PY=$WS/.venv/bin/python
CONFIG=$OV/config/euroc_mav/estimator_config.yaml

one() {
  local seq=$1 cfg=$2 rep=$3 rate=${4:-1.0}
  local bag=$HOME/euroc_data/${seq}_ros2 gt=$OV/ov_data/euroc_mav/${seq}.csv out=$RES/$seq/$cfg/run$rep config=$CONFIG
  case $seq in   # TUM-VI (dataset-room*): OpenVINS's own TUM-VI config; ground truth extracted by tumvi_gt.py
    dataset-*) config=$OV/config/tum_vi/estimator_config.yaml; gt=$WS/results/gt_tumvi/${seq}.csv ;;
  esac
  [ -f "$bag/metadata.yaml" ] || { echo "ERROR: no ROS2 bag at $bag"; return 1; }
  [ -f "$gt" ] || { echo "ERROR: no ground truth at $gt"; return 1; }
  if [ "${REALTIME:-0}" = 1 ] && pgrep -f "run_subscribe_msckf|run_simulation|run_t4d_g1|run_t4e" > /dev/null; then
    echo "ERROR: another OpenVINS process or batch is running; real-time runs need the machine to themselves"; return 1
  fi
  local sig beta="" pf=0 tr=0 sh=0 gm="" bl="" ib hc cm vr xp=() envv=(env -u NAVCORE_R_MODE -u NAVCORE_FILTER_SIGMA -u NAVCORE_ORACLE_SCALE -u NAVCORE_EPI_NU0 -u NAVCORE_ORACLE_LOGSD -u NAVCORE_GATE_LOG -u NAVCORE_G1C_PERFRAME -u NAVCORE_G1C_INNOV -u NAVCORE_IAE_B -u NAVCORE_HUBER_C -u NAVCORE_HUBER_NOGATE -u NAVCORE_IAE_ROBUST -u NAVCORE_CHANG -u NAVCORE_CHANG_M -u NAVCORE_G1C_SHUFFLE -u NAVCORE_VB_RHO -u NAVCORE_VB_ITERS -u NAVCORE_VB_GATE)
  case $cfg in
    fixed*) sig=${cfg#fixed} ;;
    g1c_b*_f*) beta=${cfg#g1c_b}; beta=${beta%%_f*}; sig=${cfg##*_f}
               envv+=(NAVCORE_R_MODE=5 NAVCORE_ORACLE_SCALE=$beta NAVCORE_NOISE_SEED=$rep) ;;
    pfr_b*_f*) beta=${cfg#pfr_b}; beta=${beta%%_f*}; sig=${cfg##*_f}; pf=1   # G1c's per-frame version
               envv+=(NAVCORE_R_MODE=5 NAVCORE_ORACLE_SCALE=$beta NAVCORE_NOISE_SEED=$rep NAVCORE_G1C_PERFRAME=1) ;;
    g1t_b*_f*) beta=${cfg#g1t_b}; beta=${beta%%_f*}; sig=${cfg##*_f}; tr=1   # improved version: trust factor on the boost
               envv+=(NAVCORE_R_MODE=5 NAVCORE_ORACLE_SCALE=$beta NAVCORE_NOISE_SEED=$rep NAVCORE_G1C_INNOV=1) ;;
    shf_b*_f*) beta=${cfg#shf_b}; beta=${beta%%_f*}; sig=${cfg##*_f}; tr=1; sh=1   # control: improved version, boosts shuffled
               envv+=(NAVCORE_R_MODE=5 NAVCORE_ORACLE_SCALE=$beta NAVCORE_NOISE_SEED=$(( rep > 0 ? rep : 1 )) NAVCORE_G1C_INNOV=1 NAVCORE_G1C_SHUFFLE=1) ;;
    vbf_r*_f*) bl=vbf; vr=${cfg#vbf_r}; vr=${vr%%_f*}; sig=${cfg##*_f}   # VB, the gate keeps the configured noise
               envv+=(NAVCORE_R_MODE=8 NAVCORE_VB_RHO=$vr NAVCORE_VB_GATE=fixed) ;;
    vbp_r*_f*) bl=vbp; vr=${cfg#vbp_r}; vr=${vr%%_f*}; sig=${cfg##*_f}   # VB, learning from every feature before the gate
               envv+=(NAVCORE_R_MODE=8 NAVCORE_VB_RHO=$vr NAVCORE_VB_GATE=pre) ;;
    vb_r*_f*) bl=vb; vr=${cfg#vb_r}; vr=${vr%%_f*}; sig=${cfg##*_f}   # baseline: variational Bayes noise scale, one value
               envv+=(NAVCORE_R_MODE=8 NAVCORE_VB_RHO=$vr) ;;
    iae_b*_f*) bl=iae; ib=${cfg#iae_b}; ib=${ib%%_f*}; sig=${cfg##*_f}   # baseline: Sage-Husa adaptive noise, one value
               envv+=(NAVCORE_R_MODE=6 NAVCORE_IAE_B=$ib) ;;
    hub_c*_f*) bl=hub; hc=${cfg#hub_c}; hc=${hc%%_f*}; sig=${cfg##*_f}   # baseline: Huber weight per feature
               envv+=(NAVCORE_R_MODE=7 NAVCORE_HUBER_C=$hc) ;;
    rsh_b*_f*) bl=rsh; ib=${cfg#rsh_b}; ib=${ib%%_f*}; sig=${cfg##*_f}   # fair baseline: Sage-Husa, median of the per-feature estimates
               envv+=(NAVCORE_R_MODE=6 NAVCORE_IAE_B=$ib NAVCORE_IAE_ROBUST=1) ;;
    rhub_c*_f*) bl=rhub; hc=${cfg#rhub_c}; hc=${hc%%_f*}; sig=${cfg##*_f}   # fair baseline: Huber, the weight replaces the gate
               envv+=(NAVCORE_R_MODE=7 NAVCORE_HUBER_C=$hc NAVCORE_HUBER_NOGATE=1) ;;
    chg_m*_f*) bl=chg; cm=${cfg#chg_m}; cm=${cm%%_f*}; sig=${cfg##*_f}   # baseline: Chang (2014), noise inflated to meet the gate
               envv+=(NAVCORE_R_MODE=7 NAVCORE_CHANG=1 NAVCORE_CHANG_M=$cm) ;;
    gate*_f*) gm=${cfg#gate}; gm=${gm%%_f*}; sig=${cfg##*_f}   # fixed noise with the chi-square gate widened gm times
               case $gm in ''|*[!0-9]*) echo "gate multiplier must be a whole number: $cfg"; return 1 ;; esac
               xp=(-p up_msckf_chi2_multipler:=$gm.0 -p up_slam_chi2_multipler:=$gm.0) ;;   # as decimals: OpenVINS reads a double
    *) echo "unknown configuration $cfg (use fixed<sigma>, g1c_b<beta>_f<sigma>, pfr_b<beta>_f<sigma>, g1t_b<beta>_f<sigma>, shf_b<beta>_f<sigma>, vb_r<rho>_f<sigma>, iae/hub/rsh/rhub/chg or gate<m>_f<sigma>)"; return 1 ;;
  esac
  local isvb=0; case $bl in vb|vbf|vbp) isvb=1 ;; esac
  sig=$(printf "%.3f" "$sig")   # ROS 2 needs a decimal point for doubles
  rm -rf "$out"; mkdir -p "$out"
  [ "$rep" = 0 ] && envv+=(NAVCORE_GATE_LOG=$out/gate.csv)
  set +u; source $WS/install/setup.bash; set -u   # ROS setup scripts are not set -u safe
  if [ "${REALTIME:-0}" = 1 ]; then
    "${envv[@]}" ros2 run ov_msckf run_subscribe_msckf "$config" --ros-args \
      -p save_total_state:=true -p filepath_est:=$out/state_estimate.txt -p filepath_std:=$out/state_deviation.txt \
      -p filepath_gt:=$out/state_groundtruth.txt -p up_msckf_sigma_px:=$sig -p up_slam_sigma_px:=$sig "${xp[@]}" > "$out/run.log" 2>&1 &
    sleep 6
    ros2 bag play "$bag" --rate "$rate" > "$out/bag.log" 2>&1
    sleep 5
    # SIGTERM, not SIGINT: a script's background job ignores SIGINT, while ROS 2 (rclcpp) shuts down cleanly on SIGTERM
    pkill -TERM -f run_subscribe_msckf
    for _ in $(seq 1 30); do pgrep -f run_subscribe_msckf > /dev/null || break; sleep 1; done
    pkill -9 -f run_subscribe_msckf 2> /dev/null
    wait 2> /dev/null
  else
    # serial: reads the bag in recorded order; '|| true' because of the known harmless segfault at ROS 2 shutdown
    local start=${BAG_START:-}
    if [ -z "$start" ]; then case $seq in MH_02_easy) start=35.0 ;; MH_03_medium) start=5.0 ;; MH_04_difficult) start=10.0 ;; MH_05_difficult) start=5.0 ;; *) start=0.0 ;; esac; fi
    start=$(printf "%.2f" "$start")   # always a decimal, so ROS 2 reads it as a double
    local dseed=0
    if [ "${DITHER:-1}" = 1 ]; then dseed=$(( rep > 0 ? rep : 1 )); fi
    "${envv[@]}" timeout -s INT -k 30 900 ros2 run ov_msckf ros2_serial_msckf "$config" --ros-args -p path_bag:=$bag -p navcore_dither_seed:=$dseed -p navcore_bag_start:=$start \
      -p save_total_state:=true -p filepath_est:=$out/state_estimate.txt -p filepath_std:=$out/state_deviation.txt \
      -p filepath_gt:=$out/state_groundtruth.txt -p up_msckf_sigma_px:=$sig -p up_slam_sigma_px:=$sig "${xp[@]}" > "$out/run.log" 2>&1 || true
    grep -q "\[NavCore\] serial: [0-9]* IMU messages" "$out/run.log" || { echo "FAIL $seq $cfg run$rep: the serial runner did not finish reading the bag (see $out/run.log)"; return 1; }
    if [ "$start" != 0.00 ] && ! grep -q "\[NavCore\] serial: skipping the first" "$out/run.log"; then
      echo "FAIL $seq $cfg run$rep: a start offset of $start s was requested but is not in the log"; return 1; fi
    if [ "$dseed" -gt 0 ] && ! grep -q "\[NavCore\] serial: IMU dither seed $dseed," "$out/run.log"; then
      echo "FAIL $seq $cfg run$rep: IMU dither seed $dseed was requested but is not in the log"; return 1; fi
  fi
  local n; n=$(grep -vc '^#' "$out/state_estimate.txt" 2> /dev/null || echo 0)
  if [ "$n" -lt 500 ]; then echo "FAIL $seq $cfg run$rep: only $n states written (see $out/run.log)"; return 1; fi
  if [ -n "$beta" ] && ! grep -q "\[NavCore\] G1c:" "$out/run.log"; then echo "FAIL $seq $cfg run$rep: no [NavCore] G1c line"; return 1; fi
  if [ -n "$beta" ] && ! grep -q "\[NavCore\] R mode 5, oracle scale $(printf "%.3f" "$beta")" "$out/run.log"; then
    echo "FAIL $seq $cfg run$rep: G1c multiplier not $beta"; return 1
  fi
  if [ "$pf" = 1 ] && ! grep -q "\[NavCore\] G1c per-frame" "$out/run.log"; then echo "FAIL $seq $cfg run$rep: per-frame switch not on"; return 1; fi
  if [ "$pf" = 0 ] && grep -q "\[NavCore\] G1c per-frame" "$out/run.log"; then echo "FAIL $seq $cfg run$rep: per-frame switch on unexpectedly"; return 1; fi
  if [ "$tr" = 1 ] && ! grep -q "\[NavCore\] G1c trust:" "$out/run.log"; then echo "FAIL $seq $cfg run$rep: improved-version switch not on"; return 1; fi
  if [ "$tr" = 0 ] && grep -q "\[NavCore\] G1c trust:" "$out/run.log"; then echo "FAIL $seq $cfg run$rep: improved-version switch on unexpectedly"; return 1; fi
  if [ "$sh" = 1 ] && ! grep -q "\[NavCore\] G1c shuffled control:" "$out/run.log"; then echo "FAIL $seq $cfg run$rep: shuffled control not on"; return 1; fi
  if [ "$sh" = 1 ] && ! grep -q "\[NavCore\] G1c shuffled boosts in" "$out/run.log"; then echo "FAIL $seq $cfg run$rep: no update was shuffled"; return 1; fi
  if [ "$sh" = 0 ] && grep -q "\[NavCore\] G1c shuffled control:" "$out/run.log"; then echo "FAIL $seq $cfg run$rep: shuffled control on unexpectedly"; return 1; fi
  if grep -q "\[NavCore\] G1c shuffle: [0-9]* lookups fell back" "$out/run.log"; then echo "FAIL $seq $cfg run$rep: shuffle lookups outside an update"; return 1; fi
  if [ "$bl" = vbf ] && ! grep -q "\[NavCore\] VB: .*gate at the configured noise)" "$out/run.log"; then echo "FAIL $seq $cfg run$rep: VB fixed-gate variant not on"; return 1; fi
  if [ "$bl" = vbp ] && ! grep -q "\[NavCore\] VB: .*learning from every feature before the gate)" "$out/run.log"; then echo "FAIL $seq $cfg run$rep: VB pre-gate variant not on"; return 1; fi
  if [ "$bl" = vb ] && ! grep -q "\[NavCore\] VB: .*learning after the gate)" "$out/run.log"; then echo "FAIL $seq $cfg run$rep: VB after-gate variant not on"; return 1; fi
  if [ "$isvb" = 1 ] && ! grep -q "\[NavCore\] VB: variational Bayes noise scale, one value for all features (forgetting $(printf "%.3f" "$vr")," "$out/run.log"; then
    echo "FAIL $seq $cfg run$rep: VB baseline not on with forgetting $vr"; return 1; fi
  if [ "$isvb" = 0 ] && grep -q "\[NavCore\] VB:" "$out/run.log"; then echo "FAIL $seq $cfg run$rep: VB on unexpectedly"; return 1; fi
  if [ "$bl" = iae ] && ! grep -q "\[NavCore\] IAE:" "$out/run.log"; then echo "FAIL $seq $cfg run$rep: Sage-Husa baseline not on"; return 1; fi
  if [ "$bl" = rsh ] && ! grep -q "\[NavCore\] IAE robust:" "$out/run.log"; then echo "FAIL $seq $cfg run$rep: robust Sage-Husa not on"; return 1; fi
  if [ "$bl" != rsh ] && grep -q "\[NavCore\] IAE robust:" "$out/run.log"; then echo "FAIL $seq $cfg run$rep: robust Sage-Husa on unexpectedly"; return 1; fi
  if [ "$bl" = rhub ] && ! grep -q "\[NavCore\] Huber no gate:" "$out/run.log"; then echo "FAIL $seq $cfg run$rep: gate-free Huber not on"; return 1; fi
  if [ "$bl" = rhub ] && ! grep -q "\[NavCore\] Huber kept" "$out/run.log"; then echo "FAIL $seq $cfg run$rep: Huber kept no gate-failing feature"; return 1; fi
  if [ "$bl" != rhub ] && grep -q "\[NavCore\] Huber no gate:" "$out/run.log"; then echo "FAIL $seq $cfg run$rep: gate-free Huber on unexpectedly"; return 1; fi
  if [ "$bl" = chg ] && ! grep -q "\[NavCore\] Chang:" "$out/run.log"; then echo "FAIL $seq $cfg run$rep: Chang baseline not on"; return 1; fi
  if [ "$bl" = chg ] && ! grep -q "\[NavCore\] Chang inflated" "$out/run.log"; then echo "FAIL $seq $cfg run$rep: Chang inflated no feature"; return 1; fi
  if [ "$bl" != chg ] && grep -q "\[NavCore\] Chang:" "$out/run.log"; then echo "FAIL $seq $cfg run$rep: Chang on unexpectedly"; return 1; fi
  if { [ "$bl" = hub ] || [ "$bl" = rhub ]; } && ! grep -q "\[NavCore\] Huber:" "$out/run.log"; then echo "FAIL $seq $cfg run$rep: Huber baseline not on"; return 1; fi
  if [ -z "$bl" ] && grep -q "\[NavCore\] \(IAE\|Huber\):" "$out/run.log"; then echo "FAIL $seq $cfg run$rep: a baseline switch is on unexpectedly"; return 1; fi
  if [ "$rep" = 0 ]; then   # the check run: every row must sit at the configured noise (fixed) or at/above it (G1c)
    [ -s "$out/gate_feat.csv" ] || { echo "FAIL $seq $cfg run0: no gate log, so the filter never made an update (start-up failed?)"; return 1; }
    local ok
    if [ "$bl" = iae ] || [ "$bl" = rsh ] || [ "$isvb" = 1 ]; then   # one adaptive value: it must have moved off the configured start value
      ok=$(awk -F, -v s="$sig" 'NR > 1 && ($5 < s * 0.999999 || $5 > s * 1.000001) {b = 1} END {print b ? 1 : 0}' "$out/gate_feat.csv")
    elif [ "$bl" = hub ] || [ "$bl" = rhub ] || [ "$bl" = chg ]; then   # Huber and Chang only inflate, and some feature must have been inflated
      ok=$(awk -F, -v s="$sig" 'NR > 1 && $5 < s * 0.999999 {b = 1} NR > 1 && $5 > s * 1.000001 {u = 1} END {print (b || !u) ? 0 : 1}' "$out/gate_feat.csv")
    elif [ -n "$beta" ]; then ok=$(awk -F, -v s="$sig" 'NR > 1 && $5 < s * 0.999999 {b = 1} END {print b ? 0 : 1}' "$out/gate_feat.csv")
    else ok=$(awk -F, -v s="$sig" 'NR > 1 && ($5 < s * 0.999999 || $5 > s * 1.000001) {b = 1} END {print b ? 0 : 1}' "$out/gate_feat.csv"); fi
    [ "$ok" = 1 ] || { echo "FAIL $seq $cfg run0: sigma_used does not match the configuration ($sig px)"; return 1; }
    [ "$(wc -l < "$out/gate_feat.csv")" -gt 100 ] || { echo "FAIL $seq $cfg run0: gate log nearly empty"; return 1; }
    if [ -n "$gm" ]; then   # the widened gate must be in effect: accepted rows within gm x the 95% chi-square point
      "$PY" - "$out/gate_feat.csv" "$gm" << 'PYEOF' || { echo "FAIL $seq $cfg run0: gate multiplier $gm not in effect"; return 1; }
import csv, sys
from scipy.stats import chi2
m = float(sys.argv[2]); n = above = bad = 0
for r in csv.DictReader(open(sys.argv[1])):
    if r['kind'] != '0' or r['accepted'] != '1':
        continue
    c, t = float(r['chi2']), chi2.ppf(0.95, int(float(r['dof'])))
    n += 1; above += c > t * 1.0001; bad += c > m * t * 1.0001
print(f'gate check: {n} accepted MSCKF rows, {above} above the standard 95% point, {bad} above {m:g} times it')
sys.exit(0 if n > 0 and bad == 0 and (m == 1 or above > 0) and (m != 1 or above == 0) else 1)
PYEOF
    fi
    if [ "$pf" = 1 ]; then   # per-frame: all MSCKF rows of one update share one value
      ok=$(awk -F, 'NR > 1 && $2 == 0 { if (!($1 in lo) || $5 < lo[$1]) lo[$1] = $5; if (!($1 in hi) || $5 > hi[$1]) hi[$1] = $5 }
                    END { b = 0; for (t in lo) if (hi[t] > lo[t] * 1.000001) b = 1; print b ? 0 : 1 }' "$out/gate_feat.csv")
      [ "$ok" = 1 ] || { echo "FAIL $seq $cfg run0: per-frame run has more than one value in a frame"; return 1; }
    fi
  fi
  "$PY" "$S/t4d_euroc_eval.py" run "$out" "$gt" || return 1
  gzip -f "$out/run.log" "$out/bag.log" "$out/gate_feat.csv" "$out/gate_slam.csv" "$out/state_deviation.txt" 2> /dev/null
  return 0
}

# stage <seq> <N> <rate> <config...>: run 0 (logged) and runs 1..N of each configuration, interleaved; skips finished runs
stage() {
  local seq=$1 n=$2 rate=$3; shift 3
  local r c
  for r in $(seq 0 "$n"); do
    for c in "$@"; do
      [ -f "$RES/$seq/$c/run$r/ate.txt" ] && continue
      one "$seq" "$c" "$r" "$rate" || { echo "STOP at $seq $c run$r"; exit 2; }
    done
  done
  if [ "${REALTIME:-0}" != 1 ]; then   # determinism: the logged run 0 and the unlogged run 1 must be identical
    for c in "$@"; do
      if ! cmp -s "$RES/$seq/$c/run0/state_estimate.txt" "$RES/$seq/$c/run1/state_estimate.txt"; then
        echo "STOP: $seq $c run 0 and run 1 differ, so the serial runner is not deterministic here"; exit 2
      fi
    done
    echo "determinism check passed for $seq: $*"
  fi
}

case ${1:-} in
  one) one "${2:?seq}" "${3:?config}" "${4:?run}" "${5:-1.0}" ;;
  calib)
    seq=${2:?seq}; n=${3:?N}; rate=${4:-1.0}
    stage "$seq" "$n" "$rate" fixed0.75 fixed1.00 fixed1.50
    fx=$("$PY" "$S/t4d_euroc_eval.py" pick "$seq" fixed) || exit 2
    f=${fx#fixed}
    stage "$seq" "$n" "$rate" "g1c_b0.5_f$f" "g1c_b1.0_f$f" "g1c_b1.5_f$f"
    gx=$("$PY" "$S/t4d_euroc_eval.py" pick "$seq" g1c) || exit 2
    printf "calibrated on %s, %s runs each, %s\nfixed %s\ng1c %s\n" "$seq" "$n" "$(date +%F)" "$fx" "$gx" > "$RES/calibration_$seq.txt"
    cat "$RES/calibration_$seq.txt"
    "$PY" "$S/t4d_euroc_eval.py" summary "$seq" ;;
  test)
    seq=${2:?seq}; n=${3:?N}; rate=${4:-1.0}
    cal=$(ls "$RES"/calibration_*.txt 2> /dev/null | head -1)
    [ -n "$cal" ] || { echo "ERROR: no calibration file; run calib on MH data first"; exit 1; }
    fx=$(awk '$1 == "fixed" {print $2}' "$cal"); gx=$(awk '$1 == "g1c" {print $2}' "$cal")
    echo "frozen calibration from $cal: $fx and $gx"
    stage "$seq" "$n" "$rate" fixed1.00 "$fx" "$gx"
    "$PY" "$S/t4d_euroc_eval.py" summary "$seq" ;;
  sweep)
    seq=${2:?seq}; n=${3:?N}; shift 3
    [ $# -gt 0 ] || { echo "sweep: list at least one configuration"; exit 1; }
    stage "$seq" "$n" 1.0 "$@"
    "$PY" "$S/t4d_euroc_eval.py" summary "$seq" ;;
  *) sed -n '2,16p' "$0"; exit 1 ;;
esac

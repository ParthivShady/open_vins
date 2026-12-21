#!/usr/bin/env python3
"""NavCore: two gate-safe variants of the variational Bayes baseline (21 Dec 2026), on top of navcore_shfvb_patch.py.

Why: on MH_01 (calibration data) the first VB, which learns only from features that pass the gate, spiralled down to
its 0.25 px clamp: a smaller noise value makes the gate stricter, which leaves only small residuals to learn from
(accepted share 26-47% against 58-72% for fixed 0.75 px). Both variants below are calibrated on MH_01 and the better
one is chosen by the usual rule; the original stays available unchanged (vb_r configurations) for the record.
  NAVCORE_VB_GATE=fixed  (vbf_r<rho>_f<sigma>): the MSCKF gate keeps the configured noise; VB learns from the features
                         that pass it and sets the noise of the update (and of the SLAM features).
  NAVCORE_VB_GATE=pre    (vbp_r<rho>_f<sigma>): VB learns from every MSCKF feature before the gate (each feature's own
                         block, as for robust Sage-Husa); the update, the SLAM features and the next gate use that value.
Unset: unchanged behaviour (learning after the gate). Every edit checks that its anchor occurs exactly once.
"""
import sys
from pathlib import Path

EDITS = []


def edit(path, old, new, count=1):
    EDITS.append((Path(path), old, new, count))


H = 'ov_msckf/src/update/NavcoreNoise.h'
M = 'ov_msckf/src/update/UpdaterMSCKF.cpp'
RUN = 'scripts/run_t4d_euroc.sh'
EV = 'scripts/t4d_euroc_eval.py'

# ---------------- NavcoreNoise.h ----------------
edit(H, '''//            forgetting factor NAVCORE_VB_RHO, NAVCORE_VB_ITERS fixed-point iterations per MSCKF update.
''', '''//            forgetting factor NAVCORE_VB_RHO, NAVCORE_VB_ITERS fixed-point iterations per MSCKF update.
//            NAVCORE_VB_GATE=fixed: the MSCKF gate keeps the configured noise; =pre: learn from every feature before
//            the gate. Unset: learn after the gate (spirals down on real data; kept for the record).
''')
edit(H, '''  bool vb_on() const { return mode == 8; }
''', '''  bool vb_on() const { return mode == 8; }
  bool vb_fixed_gate() const { return mode == 8 && vb_gate == 1; } ///< NAVCORE_VB_GATE=fixed
  bool vb_pregate() const { return mode == 8 && vb_gate == 2; }    ///< NAVCORE_VB_GATE=pre
  int vb_gate = 0;
  /// pre-gate variant: one MSCKF feature's block, in pixel units, along each eigenvector of its H P H'
  void vb_collect(double z2, double lam) {
    vb_pz2.push_back(z2);
    vb_plam.push_back(lam);
  }
  /// pre-gate variant, once per update after every feature was seen: learn, then return the value for this update
  double vb_flush(double nominal_sq) {
    if (vb_pz2.empty())
      return -1.0;
    const double s2 = vb_update(vb_pz2, vb_plam, 0.0, (int)vb_pz2.size(), nominal_sq);
    vb_pz2.clear();
    vb_plam.clear();
    return s2;
  }
  std::vector<double> vb_pz2, vb_plam;
''')
edit(H, '''    if (mode == 8)
      std::fprintf(stderr, "[NavCore] VB: variational Bayes noise scale, one value for all features (forgetting %.3f, %d iterations, clamp %.2f-%.2f px)\\n",
                   vb_rho, vb_iters, iae_min, iae_max);
''', '''    if (const char *v = std::getenv("NAVCORE_VB_GATE"))
      vb_gate = (std::string(v) == "fixed") ? 1 : (std::string(v) == "pre") ? 2 : 0;
    if (mode == 8)
      std::fprintf(stderr, "[NavCore] VB: variational Bayes noise scale, one value for all features (forgetting %.3f, %d iterations, clamp %.2f-%.2f px, %s)\\n",
                   vb_rho, vb_iters, iae_min, iae_max,
                   vb_gate == 1 ? "gate at the configured noise" : vb_gate == 2 ? "learning from every feature before the gate" : "learning after the gate");
''')

# ---------------- UpdaterMSCKF.cpp ----------------
edit(M, '''      double navcore_s2 = NavcoreNoise::get().sigma_sq((*it2)->featid, _options.sigma_pix_sq);
''', '''      double navcore_s2 = NavcoreNoise::get().sigma_sq((*it2)->featid, _options.sigma_pix_sq);
      if (NavcoreNoise::get().vb_fixed_gate()) // NavCore VB variant: the gate keeps the configured noise
        navcore_s2 = _options.sigma_pix_sq;
''')
edit(M, '''    Eigen::MatrixXd S = H_x * P_marg * H_x.transpose();
    S.diagonal() += _options.sigma_pix_sq * Eigen::VectorXd::Ones(S.rows());
''', '''    Eigen::MatrixXd S = H_x * P_marg * H_x.transpose();
    if (NavcoreNoise::get().vb_pregate()) { // NavCore VB variant: every feature's block feeds the estimate, before the gate
      const double navcore_w2v = _options.sigma_pix_sq / NavcoreNoise::get().sigma_sq(0, _options.sigma_pix_sq);
      Eigen::SelfAdjointEigenSolver<Eigen::MatrixXd> navcore_esv(S / navcore_w2v);
      const Eigen::VectorXd navcore_prv = navcore_esv.eigenvectors().transpose() * res;
      for (int k = 0; k < (int)navcore_prv.size(); k++)
        NavcoreNoise::get().vb_collect(navcore_prv(k) * navcore_prv(k) / navcore_w2v, std::max(0.0, navcore_esv.eigenvalues()(k)));
    }
    S.diagonal() += _options.sigma_pix_sq * Eigen::VectorXd::Ones(S.rows());
''')
edit(M, '''  rT3 = boost::posix_time::microsec_clock::local_time();
  navcore_row.n_gate_passed = (int)feature_vec.size();             // NavCore T.3a
''', '''  rT3 = boost::posix_time::microsec_clock::local_time();
  // NavCore VB variant (pre-gate): learn from this update's features before the early return below, so an update where
  // every feature failed the gate still raises the estimate. The rows were whitened with the value before learning.
  const double navcore_vb_s2g = NavcoreNoise::get().sigma_sq(0, _options.sigma_pix_sq);
  const double navcore_vb_pre = NavcoreNoise::get().vb_pregate() ? NavcoreNoise::get().vb_flush(_options.sigma_pix_sq) : -1.0;
  navcore_row.n_gate_passed = (int)feature_vec.size();             // NavCore T.3a
''')
edit(M, '''  if (NavcoreNoise::get().vb_on()) { // NavCore baseline: variational Bayes noise scale (Sarkka and Nummenmaa 2009)
    // every row was whitened by sqrt(configured / s2_gate), s2_gate being the shared value the gate used: back to pixels
    const double navcore_s2g = NavcoreNoise::get().sigma_sq(0, _options.sigma_pix_sq);
''', '''  if (NavcoreNoise::get().vb_pregate()) { // NavCore VB variant: already learned above; rows whitened with navcore_vb_s2g
    if (navcore_vb_pre > 0.0)
      R_big *= navcore_vb_pre / navcore_vb_s2g;
  } else if (NavcoreNoise::get().vb_on()) { // NavCore baseline: variational Bayes noise scale (Sarkka and Nummenmaa 2009)
    // every row was whitened by sqrt(configured / s2_gate), s2_gate being the shared value the gate used: back to pixels
    const double navcore_s2g = NavcoreNoise::get().vb_fixed_gate() ? _options.sigma_pix_sq : NavcoreNoise::get().sigma_sq(0, _options.sigma_pix_sq);
''')

# ---------------- run_t4d_euroc.sh ----------------
edit(RUN, '''-u NAVCORE_VB_RHO -u NAVCORE_VB_ITERS)''', '''-u NAVCORE_VB_RHO -u NAVCORE_VB_ITERS -u NAVCORE_VB_GATE)''')
edit(RUN, '''    vb_r*_f*) bl=vb;''', '''    vbf_r*_f*) bl=vbf; vr=${cfg#vbf_r}; vr=${vr%%_f*}; sig=${cfg##*_f}   # VB, the gate keeps the configured noise
               envv+=(NAVCORE_R_MODE=8 NAVCORE_VB_RHO=$vr NAVCORE_VB_GATE=fixed) ;;
    vbp_r*_f*) bl=vbp; vr=${cfg#vbp_r}; vr=${vr%%_f*}; sig=${cfg##*_f}   # VB, learning from every feature before the gate
               envv+=(NAVCORE_R_MODE=8 NAVCORE_VB_RHO=$vr NAVCORE_VB_GATE=pre) ;;
    vb_r*_f*) bl=vb;''')
edit(RUN, '''  sig=$(printf "%.3f" "$sig")   # ROS 2 needs a decimal point for doubles
''', '''  local isvb=0; case $bl in vb|vbf|vbp) isvb=1 ;; esac
  sig=$(printf "%.3f" "$sig")   # ROS 2 needs a decimal point for doubles
''')
edit(RUN, '''  if [ "$bl" = vb ] && ! grep -q "\\[NavCore\\] VB: variational Bayes''', '''  if [ "$bl" = vbf ] && ! grep -q "\\[NavCore\\] VB: .*gate at the configured noise)" "$out/run.log"; then echo "FAIL $seq $cfg run$rep: VB fixed-gate variant not on"; return 1; fi
  if [ "$bl" = vbp ] && ! grep -q "\\[NavCore\\] VB: .*learning from every feature before the gate)" "$out/run.log"; then echo "FAIL $seq $cfg run$rep: VB pre-gate variant not on"; return 1; fi
  if [ "$bl" = vb ] && ! grep -q "\\[NavCore\\] VB: .*learning after the gate)" "$out/run.log"; then echo "FAIL $seq $cfg run$rep: VB after-gate variant not on"; return 1; fi
  if [ "$isvb" = 1 ] && ! grep -q "\\[NavCore\\] VB: variational Bayes''')
edit(RUN, '''  if [ "$bl" != vb ] && grep -q "\\[NavCore\\] VB:" "$out/run.log"; then''', '''  if [ "$isvb" = 0 ] && grep -q "\\[NavCore\\] VB:" "$out/run.log"; then''')
edit(RUN, '''    if [ "$bl" = iae ] || [ "$bl" = rsh ] || [ "$bl" = vb ]; then''', '''    if [ "$bl" = iae ] || [ "$bl" = rsh ] || [ "$isvb" = 1 ]; then''')

# ---------------- t4d_euroc_eval.py ----------------
edit(EV, '''<fixed|g1c|pfr|gate|iae|hub|rsh|rhub|chg|vb>''', '''<fixed|g1c|pfr|gate|iae|hub|rsh|rhub|chg|vb|vbf|vbp>''')
edit(EV, '''    elif kind == 'gate':   # smallest widening of the gate within 2% of the best''',
     '''    elif kind in ('vbf', 'vbp'):   # VB variants: within 2% of the best, the forgetting factor closest to 0.98
        choice = min(near, key=lambda c: (abs(float(c[5:].split('_')[0]) - 0.98), meds[c]))
    elif kind == 'gate':   # smallest widening of the gate within 2% of the best''')


def main():
    texts = {}
    for path, old, new, count in EDITS:
        if path not in texts:
            if not path.exists():
                sys.exit(f'missing {path}: run from the open_vins source folder')
            texts[path] = path.read_text()
        if 'g1c_shuffle_prepare' not in Path(M).read_text():
            sys.exit('navcore_shfvb_patch.py must be applied first')
        n = texts[path].count(old)
        if n != count:
            if 'vb_pregate' in texts[path] or 'NAVCORE_VB_GATE' in texts[path] or "'vbf'" in texts[path]:
                sys.exit(f'{path}: already patched? (anchor found {n} times)')
            sys.exit(f'{path}: anchor found {n} times, expected {count}:\n{old[:200]}')
        texts[path] = texts[path].replace(old, new)
    for path, text in texts.items():
        path.write_text(text)
        print(f'patched {path}')
    print('VB gate variants: patch applied')


if __name__ == '__main__':
    main()

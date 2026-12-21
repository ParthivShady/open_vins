#!/usr/bin/env python3
"""NavCore: shuffled-boost control and variational Bayes baseline (locked plan, 20 Dec 2026).

Shuffled-boost control (NAVCORE_R_MODE=5, NAVCORE_G1C_INNOV=1, NAVCORE_G1C_SHUFFLE=1):
  the improved version, except that within each update (MSCKF update, SLAM update, SLAM initialisation) the
  per-feature boosts the stereo test proposes (the same values) are reassigned at random among that update's
  features, seeded by NAVCORE_NOISE_SEED. The trust factor is fed by each feature's own stereo flag, as in the
  improved version, so the amount of inflation is the same and only its assignment is random.
Variational Bayes baseline (NAVCORE_R_MODE=8, NAVCORE_VB_RHO, NAVCORE_VB_ITERS):
  one pixel-noise variance s2 for every feature, inverse-Gamma posterior (Sarkka and Nummenmaa, IEEE TAC 54(3),
  2009), learned from the stacked MSCKF update after the gate: forgetting factor rho on alpha and beta, then
  NAVCORE_VB_ITERS (default 3) fixed-point iterations starting from the previous estimate. The final state update
  uses the last iteration's value. Rows removed by OpenVINS's measurement compression are pure noise and are kept
  in the statistics through their squared norm. Clamp 0.25-10 px as for Sage-Husa.
Run from the open_vins source folder. Every edit checks that its anchor occurs exactly once; nothing is written
unless all edits apply. Unset switches leave every existing mode byte-identical.
"""
import sys
from pathlib import Path

EDITS = []


def edit(path, old, new, count=1):
    EDITS.append((Path(path), old, new, count))


H = 'ov_msckf/src/update/NavcoreNoise.h'
M = 'ov_msckf/src/update/UpdaterMSCKF.cpp'
SL = 'ov_msckf/src/update/UpdaterSLAM.cpp'
RUN = 'scripts/run_t4d_euroc.sh'
EV = 'scripts/t4d_euroc_eval.py'

# ---------------- NavcoreNoise.h ----------------
edit(H, '''//            flagged features add beta^2 (S/m - L). L uses per-feature normalisation (exact for mixed m).
''', '''//            flagged features add beta^2 (S/m - L). L uses per-feature normalisation (exact for mixed m).
//   Shuffled-boost control: mode 5 with NAVCORE_G1C_SHUFFLE=1 reassigns each update's boosts at random among its
//            features (seeded by NAVCORE_NOISE_SEED); the trust factor still uses each feature's own flag.
//   Variational Bayes baseline: NAVCORE_R_MODE=8, one inverse-Gamma noise scale (Sarkka and Nummenmaa 2009),
//            forgetting factor NAVCORE_VB_RHO, NAVCORE_VB_ITERS fixed-point iterations per MSCKF update.
''')

edit(H, '''    if (mode == 6) // baseline: Sage-Husa adaptive noise, one value for every feature
      return iae_s2 > 0.0 ? iae_s2 : nominal_sq;
''', '''    if (mode == 6) // baseline: Sage-Husa adaptive noise, one value for every feature
      return iae_s2 > 0.0 ? iae_s2 : nominal_sq;
    if (mode == 8) // baseline: variational Bayes noise scale, one value for every feature
      return vb_s2 > 0.0 ? vb_s2 : nominal_sq;
''')

edit(H, '''  // ---- published baselines (modes 6 and 7) ----
''', '''  // ---- variational Bayes baseline (mode 8) ----
  bool vb_on() const { return mode == 8; }
  double vb_s2 = -1.0; ///< mode 8: current shared pixel-noise variance (px^2); -1 until the first update
  /// Stacked MSCKF update in pixel units: z2 and lam are the squared residual and the eigenvalue of H P H' along each
  /// eigenvector, disc the squared norm of the rows removed by the compression (pure noise), n_all the rows before
  /// compression. Returns the variance the final state update must use.
  double vb_update(const std::vector<double> &z2, const std::vector<double> &lam, double disc, int n_all, double nominal_sq) {
    if (n_all <= 0 || z2.size() != lam.size())
      return vb_s2 > 0.0 ? vb_s2 : nominal_sq;
    if (!(vb_alpha > 0.0)) { // prior: one pseudo-observation at the configured noise
      vb_alpha = 1.0;
      vb_beta = nominal_sq;
    }
    const double a0 = vb_rho * vb_alpha, b0 = vb_rho * vb_beta; // forgetting: same mean, wider
    const double a = a0 + 0.5 * n_all;
    auto clamp = [this](double s2) { return std::min(iae_max * iae_max, std::max(iae_min * iae_min, s2)); };
    double s2 = clamp(b0 / a0), b = b0;
    for (int i = 0; i < vb_iters; i++) {
      if (i > 0)
        s2 = clamp(b / a);
      double q = disc; // E||y - H x||^2 + tr(H P+ H') at this s2, along each eigenvector of H P H'
      for (size_t k = 0; k < z2.size(); k++) {
        const double d = lam[k] + s2;
        q += s2 * s2 * z2[k] / (d * d) + s2 * lam[k] / d;
      }
      b = b0 + 0.5 * q;
    }
    vb_alpha = a;
    vb_beta = b;
    vb_s2 = clamp(b / a);
    if (++vb_k == 1 || vb_k % 200 == 0)
      std::fprintf(stderr, "[NavCore] VB sigma %.3f px after %d updates\\n", std::sqrt(vb_s2), vb_k);
    return s2; // the value the last iteration's state posterior was computed with
  }

  // ---- shuffled-boost control (mode 5, NAVCORE_G1C_SHUFFLE=1) ----
  /// Once per update, before its features' noise is chosen: permute the boosts the stereo test proposes for them
  void g1c_shuffle_prepare(const std::vector<size_t> &ids) {
    if (mode != 5 || !g1c_shuffle || g1c_perframe)
      return;
    shf_boost.clear();
    std::vector<double> b;
    b.reserve(ids.size());
    for (size_t id : ids)
      b.push_back(g1c_boost(id));
    unsigned long long z = splitmix(splitmix(noise_seed + 0x2545F4914F6CDD1DULL) ^ (unsigned long long)(++shf_k));
    for (size_t i = b.size(); i > 1; i--) { // Fisher-Yates
      z = splitmix(z);
      std::swap(b[i - 1], b[(size_t)(z % i)]);
    }
    for (size_t i = 0; i < ids.size(); i++) {
      shf_boost[ids[i]] = b[i];
      if (b[i] > 0.0)
        shf_n++;
    }
    if (shf_k == 1 || shf_k % 1000 == 0)
      std::fprintf(stderr, "[NavCore] G1c shuffled boosts in %ld updates (%ld boosts reassigned)\\n", shf_k, shf_n);
  }
  bool g1c_shuffle = false; ///< NAVCORE_G1C_SHUFFLE=1

  // ---- published baselines (modes 6 and 7) ----
''')

edit(H, '''    if (g1c_perframe) // per-frame version: frame level only, no per-feature excess
      return base;
    auto it = epi_acc.find(featid);
''', '''    if (g1c_perframe) // per-frame version: frame level only, no per-feature excess
      return base;
    if (g1c_shuffle) { // control: this update's boosts, the same values, reassigned at random among its features
      auto sit = shf_boost.find(featid);
      if (sit != shf_boost.end())
        return base + (g1c_innov ? g1c_trust : 1.0) * sit->second;
      if (++shf_fallback == 1 || shf_fallback % 100 == 0)
        std::fprintf(stderr, "[NavCore] G1c shuffle: %ld lookups fell back to the feature's own boost\\n", shf_fallback);
    }
    auto it = epi_acc.find(featid);
''')

edit(H, '''    if (const char *v = std::getenv("NAVCORE_IAE_B"))
      iae_b = std::atof(v);
''', '''    if (const char *v = std::getenv("NAVCORE_G1C_SHUFFLE"))
      g1c_shuffle = (v[0] == '1');
    if (mode == 5 && g1c_shuffle && !g1c_perframe)
      std::fprintf(stderr, "[NavCore] G1c shuffled control: each update's boosts reassigned at random among its features (seed %llu)\\n",
                   noise_seed);
    if (const char *v = std::getenv("NAVCORE_VB_RHO"))
      vb_rho = std::atof(v);
    if (const char *v = std::getenv("NAVCORE_VB_ITERS"))
      vb_iters = std::max(1, std::atoi(v));
    if (mode == 8)
      std::fprintf(stderr, "[NavCore] VB: variational Bayes noise scale, one value for all features (forgetting %.3f, %d iterations, clamp %.2f-%.2f px)\\n",
                   vb_rho, vb_iters, iae_min, iae_max);
    if (const char *v = std::getenv("NAVCORE_IAE_B"))
      iae_b = std::atof(v);
''')

edit(H, '''  double g1c_trust_rate = 0.1; ///< fraction of the way the trust factor moves per frame (fixed by design)
''', '''  double vb_rho = 0.98, vb_alpha = -1.0, vb_beta = -1.0; ///< mode 8: forgetting factor and inverse-Gamma posterior
  int vb_iters = 3, vb_k = 0;
  long shf_k = 0, shf_n = 0;                    ///< shuffled control: updates prepared, boosts reassigned
  mutable long shf_fallback = 0;                ///< lookups outside a prepared update (should stay 0)
  std::unordered_map<size_t, double> shf_boost; ///< shuffled control: featid -> boost for the current update
  static unsigned long long splitmix(unsigned long long z) {
    z += 0x9E3779B97F4A7C15ULL;
    z = (z ^ (z >> 30)) * 0xBF58476D1CE4E5B9ULL;
    z = (z ^ (z >> 27)) * 0x94D049BB133111EBULL;
    return z ^ (z >> 31);
  }
  double g1c_trust_rate = 0.1; ///< fraction of the way the trust factor moves per frame (fixed by design)
''')

# ---------------- UpdaterMSCKF.cpp ----------------
edit(M, '''  navcore_row.n_after_tri = (int)feature_vec.size(); // NavCore T.3a
''', '''  navcore_row.n_after_tri = (int)feature_vec.size(); // NavCore T.3a
  { // NavCore control: shuffled boosts, one permutation per update (no-op unless NAVCORE_G1C_SHUFFLE=1)
    std::vector<size_t> navcore_ids;
    for (const auto &navcore_f : feature_vec)
      navcore_ids.push_back(navcore_f->featid);
    NavcoreNoise::get().g1c_shuffle_prepare(navcore_ids);
  }
''')

edit(M, '''  navcore_row.exit_code = 2; // NavCore T.3a

  // 5. Perform measurement compression
''', '''  navcore_row.exit_code = 2; // NavCore T.3a
  const double navcore_r2_all = res_big.squaredNorm(); // NavCore VB baseline: residual energy before the compression
  const int navcore_n_all = (int)res_big.rows();

  // 5. Perform measurement compression
''')

edit(M, '''  Eigen::MatrixXd R_big = _options.sigma_pix_sq * Eigen::MatrixXd::Identity(res_big.rows(), res_big.rows());
''', '''  Eigen::MatrixXd R_big = _options.sigma_pix_sq * Eigen::MatrixXd::Identity(res_big.rows(), res_big.rows());
  if (NavcoreNoise::get().vb_on()) { // NavCore baseline: variational Bayes noise scale (Sarkka and Nummenmaa 2009)
    // every row was whitened by sqrt(configured / s2_gate), s2_gate being the shared value the gate used: back to pixels
    const double navcore_s2g = NavcoreNoise::get().sigma_sq(0, _options.sigma_pix_sq);
    const double navcore_w2 = _options.sigma_pix_sq / navcore_s2g;
    Eigen::MatrixXd navcore_P = StateHelper::get_marginal_covariance(state, Hx_order_big);
    Eigen::MatrixXd navcore_A = Hx_big * navcore_P * Hx_big.transpose() / navcore_w2;
    Eigen::SelfAdjointEigenSolver<Eigen::MatrixXd> navcore_es(navcore_A);
    const Eigen::VectorXd navcore_proj = navcore_es.eigenvectors().transpose() * res_big;
    std::vector<double> navcore_z2(navcore_proj.size()), navcore_lam(navcore_proj.size());
    for (int k = 0; k < (int)navcore_proj.size(); k++) {
      navcore_z2[k] = navcore_proj(k) * navcore_proj(k) / navcore_w2;
      navcore_lam[k] = std::max(0.0, navcore_es.eigenvalues()(k));
    }
    const double navcore_disc = std::max(0.0, navcore_r2_all - res_big.squaredNorm()) / navcore_w2; // rows the compression removed
    const double navcore_s2 = NavcoreNoise::get().vb_update(navcore_z2, navcore_lam, navcore_disc, navcore_n_all, _options.sigma_pix_sq);
    R_big *= navcore_s2 / navcore_s2g; // whitened rows: configured x s2 / s2_gate is s2 in pixel units
  }
''')

# ---------------- UpdaterSLAM.cpp ----------------
edit(SL, '''  rT2 = boost::posix_time::microsec_clock::local_time();

  // 4. Compute linear system for each feature, nullspace project, and reject
  auto it2 = feature_vec.begin();
''', '''  rT2 = boost::posix_time::microsec_clock::local_time();

  { // NavCore control: shuffled boosts, one permutation per SLAM initialisation (no-op unless NAVCORE_G1C_SHUFFLE=1)
    std::vector<size_t> navcore_ids;
    for (const auto &navcore_f : feature_vec)
      navcore_ids.push_back(navcore_f->featid);
    NavcoreNoise::get().g1c_shuffle_prepare(navcore_ids);
  }

  // 4. Compute linear system for each feature, nullspace project, and reject
  auto it2 = feature_vec.begin();
''')

edit(SL, '''  size_t ct_meas = 0;

  // 4. Compute linear system for each feature, nullspace project, and reject
  auto it2 = feature_vec.begin();
''', '''  size_t ct_meas = 0;

  { // NavCore control: shuffled boosts, one permutation per SLAM update (no-op unless NAVCORE_G1C_SHUFFLE=1)
    std::vector<size_t> navcore_ids;
    for (const auto &navcore_f : feature_vec)
      navcore_ids.push_back(navcore_f->featid);
    NavcoreNoise::get().g1c_shuffle_prepare(navcore_ids);
  }

  // 4. Compute linear system for each feature, nullspace project, and reject
  auto it2 = feature_vec.begin();
''')

# ---------------- run_t4d_euroc.sh ----------------
edit(RUN, '''-u NAVCORE_CHANG -u NAVCORE_CHANG_M)''',
     '''-u NAVCORE_CHANG -u NAVCORE_CHANG_M -u NAVCORE_G1C_SHUFFLE -u NAVCORE_VB_RHO -u NAVCORE_VB_ITERS)''')
edit(RUN, '''  local sig beta="" pf=0 tr=0 gm="" bl="" ib hc cm xp=()''', '''  local sig beta="" pf=0 tr=0 sh=0 gm="" bl="" ib hc cm vr xp=()''')
edit(RUN, '''    iae_b*_f*) bl=iae;''', '''    shf_b*_f*) beta=${cfg#shf_b}; beta=${beta%%_f*}; sig=${cfg##*_f}; tr=1; sh=1   # control: improved version, boosts shuffled
               envv+=(NAVCORE_R_MODE=5 NAVCORE_ORACLE_SCALE=$beta NAVCORE_NOISE_SEED=$(( rep > 0 ? rep : 1 )) NAVCORE_G1C_INNOV=1 NAVCORE_G1C_SHUFFLE=1) ;;
    vb_r*_f*) bl=vb; vr=${cfg#vb_r}; vr=${vr%%_f*}; sig=${cfg##*_f}   # baseline: variational Bayes noise scale, one value
               envv+=(NAVCORE_R_MODE=8 NAVCORE_VB_RHO=$vr) ;;
    iae_b*_f*) bl=iae;''')
edit(RUN, '''  if [ "$bl" = iae ] && ! grep -q "\\[NavCore\\] IAE:" "$out/run.log"; then''',
     '''  if [ "$sh" = 1 ] && ! grep -q "\\[NavCore\\] G1c shuffled control:" "$out/run.log"; then echo "FAIL $seq $cfg run$rep: shuffled control not on"; return 1; fi
  if [ "$sh" = 1 ] && ! grep -q "\\[NavCore\\] G1c shuffled boosts in" "$out/run.log"; then echo "FAIL $seq $cfg run$rep: no update was shuffled"; return 1; fi
  if [ "$sh" = 0 ] && grep -q "\\[NavCore\\] G1c shuffled control:" "$out/run.log"; then echo "FAIL $seq $cfg run$rep: shuffled control on unexpectedly"; return 1; fi
  if grep -q "\\[NavCore\\] G1c shuffle: [0-9]* lookups fell back" "$out/run.log"; then echo "FAIL $seq $cfg run$rep: shuffle lookups outside an update"; return 1; fi
  if [ "$bl" = vb ] && ! grep -q "\\[NavCore\\] VB: variational Bayes noise scale, one value for all features (forgetting $(printf "%.3f" "$vr")," "$out/run.log"; then
    echo "FAIL $seq $cfg run$rep: VB baseline not on with forgetting $vr"; return 1; fi
  if [ "$bl" != vb ] && grep -q "\\[NavCore\\] VB:" "$out/run.log"; then echo "FAIL $seq $cfg run$rep: VB on unexpectedly"; return 1; fi
  if [ "$bl" = iae ] && ! grep -q "\\[NavCore\\] IAE:" "$out/run.log"; then''')
edit(RUN, '''    if [ "$bl" = iae ] || [ "$bl" = rsh ]; then   # one adaptive value: it must have moved off the configured start value''',
     '''    if [ "$bl" = iae ] || [ "$bl" = rsh ] || [ "$bl" = vb ]; then   # one adaptive value: it must have moved off the configured start value''')
edit(RUN, '''(use fixed<sigma>, g1c_b<beta>_f<sigma>, pfr_b<beta>_f<sigma> or gate<m>_f<sigma>)''',
     '''(use fixed<sigma>, g1c_b<beta>_f<sigma>, pfr_b<beta>_f<sigma>, g1t_b<beta>_f<sigma>, shf_b<beta>_f<sigma>, vb_r<rho>_f<sigma>, iae/hub/rsh/rhub/chg or gate<m>_f<sigma>)''')

# ---------------- t4d_euroc_eval.py ----------------
edit(EV, '''<fixed|g1c|pfr|gate|iae|hub|rsh|rhub|chg>''', '''<fixed|g1c|pfr|gate|iae|hub|rsh|rhub|chg|vb>''')
edit(EV, '''        pairs += [(g, b) for g in res if g.startswith('g1t') for b in fixedlike + [c for c in res if c.startswith('g1c') or c.startswith('pfr')]]
''', '''        pairs += [(g, b) for g in res if g.startswith('g1t') for b in fixedlike + [c for c in res if c.startswith('g1c') or c.startswith('pfr') or c.startswith('shf')]]
        pairs += [(g, b) for g in res if g.startswith('shf') for b in fixedlike]
''')
edit(EV, '''c.startswith('rhub') or c.startswith('chg')]   # published adaptive baselines''',
     '''c.startswith('rhub') or c.startswith('chg') or c.startswith('vb')]   # published adaptive baselines''')
edit(EV, '''        for g in [c for c in res if c.startswith('g1c') or c.startswith('pfr') or c.startswith('g1t')]:''',
     '''        for g in [c for c in res if c.startswith('g1c') or c.startswith('pfr') or c.startswith('g1t') or c.startswith('shf')]:''')
edit(EV, '''    elif kind == 'gate':   # smallest widening of the gate within 2% of the best''',
     '''    elif kind == 'vb':   # VB: within 2% of the best, the forgetting factor closest to 0.98 (middle of the grid, as for Sage-Husa)
        choice = min(near, key=lambda c: (abs(float(c[4:].split('_')[0]) - 0.98), meds[c]))
    elif kind == 'gate':   # smallest widening of the gate within 2% of the best''')


def main():
    texts = {}
    for path, old, new, count in EDITS:
        if path not in texts:
            if not path.exists():
                sys.exit(f'missing {path}: run from the open_vins source folder')
            texts[path] = path.read_text()
        n = texts[path].count(old)
        if n != count:
            if texts[path].count(new) == count and 'NAVCORE_G1C_SHUFFLE' in texts[path] + new:
                sys.exit(f'{path}: already patched? (anchor found {n} times, replacement {texts[path].count(new)} times)')
            sys.exit(f'{path}: anchor found {n} times, expected {count}:\n{old[:200]}')
        texts[path] = texts[path].replace(old, new)
    for path, text in texts.items():
        path.write_text(text)
        print(f'patched {path}')
    print('shuffled-boost control and VB baseline: patch applied')


if __name__ == '__main__':
    main()

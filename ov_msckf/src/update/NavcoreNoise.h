#ifndef NAVCORE_NOISE_H
#define NAVCORE_NOISE_H

// NavCore T.4: per-feature measurement noise, simulation-oracle test path.
//   NAVCORE_R_MODE        unset or 0: stock filter (bit-identical); 1: oracle per-feature sigma
//   NAVCORE_ORACLE_SCALE  beta, multiplies the oracle sigma (default 1.0)
//   T.4d G1: NAVCORE_R_MODE=3: stereo epipolar sigma estimate (computed in VioManager), shrunk toward the
//            frame mean with NAVCORE_EPI_NU0 pseudo-samples (default 5); beta applies as in mode 1.
//            NAVCORE_ORACLE_LOGSD (mode 1): noisy oracle, one log-normal factor per feature with this
//            spread (default 0 = exact oracle), seeded by NAVCORE_NOISE_SEED.
//   T.4d G1b: NAVCORE_R_MODE=4: robust frame level L (25th percentile of per-feature means); a feature gets
//            its own value only if clearly noisier than L (chi-square test, 1%); otherwise L. Beta applies.
//   T.4d G1c: NAVCORE_R_MODE=5: configured sigma as a floor, raised to beta^2 L when the frame is noisier;
//            flagged features add beta^2 (S/m - L). L uses per-feature normalisation (exact for mixed m).
//   Shuffled-boost control: mode 5 with NAVCORE_G1C_SHUFFLE=1 reassigns each update's boosts at random among its
//            features (seeded by NAVCORE_NOISE_SEED); the trust factor still uses each feature's own flag.
//   Variational Bayes baseline: NAVCORE_R_MODE=8, one inverse-Gamma noise scale (Sarkka and Nummenmaa 2009),
//            forgetting factor NAVCORE_VB_RHO, NAVCORE_VB_ITERS fixed-point iterations per MSCKF update.
//            NAVCORE_VB_GATE=fixed: the MSCKF gate keeps the configured noise; =pre: learn from every feature before
//            the gate. Unset: learn after the gate (spirals down on real data; kept for the record).
// The oracle is connected only in run_simulation.cpp. Without it, mode 1 falls back to nominal noise.

#include <cstdio>
#include <cstdlib>
#include <functional>
#include <cmath>
#include <fstream>
#include <iomanip>
#include <string>
#include <unordered_map>
#include <utility>
#include <algorithm>
#include <vector>

namespace ov_msckf {

class NavcoreNoise {
public:
  static NavcoreNoise &get() {
    static NavcoreNoise instance;
    return instance;
  }

  /// True pixel sigma of a feature id (connected by the simulator)
  std::function<double(size_t)> oracle_sigma;

  /// Pixel variance to use for this feature; nominal_sq unless mode 1 with an oracle connected
  double sigma_sq(size_t featid, double nominal_sq) {
    if (mode == 6) // baseline: Sage-Husa adaptive noise, one value for every feature
      return iae_s2 > 0.0 ? iae_s2 : nominal_sq;
    if (mode == 8) // baseline: variational Bayes noise scale, one value for every feature
      return vb_s2 > 0.0 ? vb_s2 : nominal_sq;
    if (mode == 7) { // baseline: Huber weight per MSCKF feature (set by UpdaterMSCKF), configured noise otherwise
      auto it = huber_s2.find(featid);
      return it != huber_s2.end() ? it->second : nominal_sq;
    }
    if (mode == 3) // T.4d G1: stereo epipolar estimate (estimator document, Sec. 3.2)
      return scale * scale * epi_sigma_sq(featid, nominal_sq);
    if (mode == 5) // T.4d G1c: configured noise as a floor; flagged features add their measured excess
      return g1c_sigma_sq(featid, nominal_sq);
    if (mode == 4) // T.4d G1b: robust frame level; own value only if clearly noisier
      return scale * scale * g1b_sigma_sq(featid, nominal_sq);
    if (mode == 2) // T.4b: one pooled value for every feature in the frame (set by the simulator loop)
      return (pool_sigma_sq > 0.0) ? scale * scale * pool_sigma_sq : nominal_sq;
    if (mode != 1)
      return nominal_sq;
    if (!oracle_sigma) {
      if (!warned) {
        std::fprintf(stderr, "[NavCore] NAVCORE_R_MODE=1 but no oracle connected; using nominal noise\n");
        warned = true;
      }
      return nominal_sq;
    }
    double s = scale * oracle_sigma(featid);
    if (oracle_logsd > 0.0) // T.4d G1: noisy oracle, one fixed log-normal factor per feature
      s *= std::exp(oracle_logsd * unit_normal(featid));
    return s * s;
  }

  // ---- variational Bayes baseline (mode 8) ----
  bool vb_on() const { return mode == 8; }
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
      std::fprintf(stderr, "[NavCore] VB sigma %.3f px after %d updates\n", std::sqrt(vb_s2), vb_k);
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
      std::fprintf(stderr, "[NavCore] G1c shuffled boosts in %ld updates (%ld boosts reassigned)\n", shf_k, shf_n);
  }
  bool g1c_shuffle = false; ///< NAVCORE_G1C_SHUFFLE=1

  // ---- published baselines (modes 6 and 7) ----
  bool huber_on() const { return mode == 7; }
  /// mode 7 with NAVCORE_HUBER_NOGATE=1: the weight replaces the chi-square gate
  bool huber_keeps_gated() const { return mode == 7 && (huber_nogate || chang); }
  /// mode 7 with NAVCORE_CHANG=1: Chang (2014) inflation instead of rejection
  bool chang_on() const { return mode == 7 && chang; }
  double chang_set(size_t featid, double lam, double nominal_sq) {
    const double s2 = lam * nominal_sq;
    huber_s2[featid] = s2;
    if (lam > 1.0 && (++chang_n == 1 || chang_n % 100 == 0))
      std::fprintf(stderr, "[NavCore] Chang inflated %ld features\n", chang_n);
    return s2;
  }
  bool chang = false;  ///< NAVCORE_CHANG=1
  double chang_m = 1.0; ///< NAVCORE_CHANG_M: threshold as a multiple of the 95% gate
  long chang_n = 0;
  void huber_note_kept() {
    if (++huber_kept == 1 || huber_kept % 100 == 0)
      std::fprintf(stderr, "[NavCore] Huber kept %ld gate-failing features (weight replaces the gate)\n", huber_kept);
  }
  /// mode 7: weight c/u beyond the threshold, u = sqrt(chi2/dof) at the configured noise; stores and returns the
  /// feature's variance (configured / weight)
  double huber_set(size_t featid, double u, double nominal_sq) {
    const double w = (u > huber_c) ? huber_c / u : 1.0;
    const double s2 = nominal_sq / w;
    huber_s2[featid] = s2;
    return s2;
  }
  /// UpdaterMSCKF, once per feature before its noise is chosen: a new update (timestamp) folds the previous one
  void msckf_feature_begin(double t) {
    if (t != iae_t) {
      iae_fold();
      iae_t = t;
      huber_s2.clear(); // Huber values belong to one update only
    }
  }
  /// mode 6, after the chi-square test; res and S are whitened by sqrt(nominal / used), S = H P H' + nominal I
  void iae_feedback(size_t featid, double res_sq, double S_trace, int dof, double nominal_sq) {
    if (mode != 6 || dof <= 0)
      return;
    const double w2 = nominal_sq / sigma_sq(featid, nominal_sq);                   // whitening factor squared
    const double rr = res_sq / w2, hph = (S_trace - dof * nominal_sq) / w2;         // back to pixel units
    const double iae_e = (rr - hph) / dof; // unbiased one-feature estimate of the pixel-noise variance
    if (iae_robust)
      iae_vals.push_back(iae_e);
    else
      iae_sum += iae_e;
    iae_n++;
    iae_nominal = nominal_sq;
  }
  double iae_s2 = -1.0; ///< mode 6: current shared pixel-noise variance (px^2); -1 until the first update
  int mode = 0;
  double pool_sigma_sq = -1.0; ///< T.4b: mean true sigma^2 over the current frame (mode 2)
  double scale = 1.0;
  double epi_nu0 = 5.0;              ///< T.4d G1, mode 3: prior weight in pseudo-samples
  double oracle_logsd = 0.0;         ///< T.4d G1, mode 1: log-spread of the noisy oracle
  unsigned long long noise_seed = 0; ///< T.4d G1: seed of that error
  double epi_pool = -1.0;            ///< T.4d G1, mode 3: mean Sampson d^2 over the current frame (px^2)

  /// T.4d G1, mode 3: called by VioManager once per frame, before the updates
  void epi_begin_frame() {
    epi_fsum = 0.0;
    epi_fn = 0;
    epi_frame_ids.clear();
    epi_frame_d2.clear();
  }
  void epi_add(size_t featid, double d2) {
    auto &a = epi_acc[featid];
    a.first += d2;
    a.second += 1.0;
    epi_fsum += d2;
    epi_fn++;
    epi_frame_ids.push_back(featid);
    epi_frame_d2.push_back(d2);
  }
  void epi_end_frame() {
    if (epi_fn > 0)
      epi_pool = epi_fsum / epi_fn;
    if (mode == 4)
      g1b_update_level();
    if (mode == 5)
      g1c_update_level();
  }
  /// (nu0 * frame mean + sum of the feature's d^2) / (nu0 + its number of samples), px^2, before beta
  double epi_sigma_sq(size_t featid, double nominal_sq) const {
    if (!(epi_pool > 0.0))
      return nominal_sq;
    double S = 0.0, m = 0.0;
    auto it = epi_acc.find(featid);
    if (it != epi_acc.end()) {
      S = it->second.first;
      m = it->second.second;
    }
    return (epi_nu0 + m > 0.0) ? (epi_nu0 * epi_pool + S) / (epi_nu0 + m) : epi_pool;
  }

  // ---- T.4d G1b (mode 4) ----
  double g1b_level = -1.0;      ///< robust frame level L (px^2), before beta
  double g1b_z = 2.3263479;     ///< normal score of the 1% test (one-sided)
  double g1b_q = 0.25;          ///< quantile of the per-feature means used for L
  double g1b_zq = -0.6744898;   ///< its normal score
  double g1b_min_test = 3.0, g1b_min_level = 5.0;
  /// Wilson-Hilferty: the point of chi2(m) at normal score z
  static double chi2_point(double m, double z) {
    const double a = 2.0 / (9.0 * m), c = 1.0 - a + z * std::sqrt(a);
    return m * c * c * c;
  }
  void g1b_update_level() {
    std::vector<double> means, ms;
    for (size_t id : epi_frame_ids) {
      auto it = epi_acc.find(id);
      if (it != epi_acc.end() && it->second.second >= g1b_min_level) {
        means.push_back(it->second.first / it->second.second);
        ms.push_back(it->second.second);
      }
    }
    if (means.size() >= 10) {
      const size_t k = (size_t)(g1b_q * (means.size() - 1));
      std::nth_element(means.begin(), means.begin() + k, means.end());
      std::nth_element(ms.begin(), ms.begin() + ms.size() / 2, ms.end());
      const double mm = ms[ms.size() / 2];
      g1b_level = means[k] / (chi2_point(mm, g1b_zq) / mm);
    } else if (epi_frame_d2.size() >= 10 && !(g1b_level > 0.0)) {
      // start-up only: median single sample over the median of chi2(1)
      std::vector<double> d = epi_frame_d2;
      std::nth_element(d.begin(), d.begin() + d.size() / 2, d.end());
      g1b_level = d[d.size() / 2] / 0.4549364;
    }
  }
  // ---- T.4d G1c (mode 5) ----
  /// L from per-feature means each divided by its own chi2(m)/m quantile: exact for any mix of track lengths
  void g1c_update_level() {
    g1c_fold(); // improved version: last frame's residual feedback moves the trust factor (no-op when off)
    std::vector<double> z;
    for (size_t id : epi_frame_ids) {
      auto it = epi_acc.find(id);
      if (it != epi_acc.end() && it->second.second >= g1b_min_level) {
        const double m = it->second.second;
        z.push_back((it->second.first / m) / (chi2_point(m, g1b_zq) / m));
      }
    }
    if (z.size() >= 10) {
      const size_t k = (size_t)(g1b_q * (z.size() - 1));
      std::nth_element(z.begin(), z.begin() + k, z.end());
      g1b_level = z[k];
    } else if (epi_frame_d2.size() >= 10 && !(g1b_level > 0.0)) {
      std::vector<double> d = epi_frame_d2;   // start-up only
      std::nth_element(d.begin(), d.begin() + d.size() / 2, d.end());
      g1b_level = d[d.size() / 2] / 0.4549364;
    }
  }
  // ---- improved version (NAVCORE_G1C_INNOV=1): trust factor on the per-feature boost ----
  /// The boost the stereo check proposes for this feature (px^2, includes beta); 0 if not clearly noisier
  double g1c_boost(size_t featid) const {
    if (!(g1b_level > 0.0) || g1c_perframe)
      return 0.0;
    auto it = epi_acc.find(featid);
    if (it == epi_acc.end() || it->second.second < g1b_min_test)
      return 0.0;
    const double S = it->second.first, m = it->second.second;
    if (S / g1b_level > chi2_point(m, g1b_z))
      return scale * scale * std::max(0.0, S / m - g1b_level);
    return 0.0;
  }
  /// Every MSCKF feature after its chi-square test: residual energy per dimension, (chi2/dof) x its variance,
  /// collected separately for flagged features (with their proposed boost) and the others
  void g1c_feedback(size_t featid, int dof, double chi2, double nominal_sq) {
    if (mode != 5 || !g1c_innov || g1c_perframe || dof <= 0 || !std::isfinite(chi2))
      return;
    const double e2 = std::min(chi2 / dof, 50.0) * g1c_sigma_sq(featid, nominal_sq);
    const double b = g1c_boost(featid);
    if (b > 0.0) {
      fb_flag_e2.push_back(e2);
      fb_flag_boost.push_back(b);
    } else {
      fb_rest_e2.push_back(e2);
    }
  }
  double g1c_trust = 1.0; ///< trust factor in [0, 1] on the per-feature boost (improved version)
  /// max(configured, beta^2 L), plus beta^2 (S/m - L) for a feature clearly noisier than L. Includes beta.
  double g1c_sigma_sq(size_t featid, double nominal_sq) const {
    if (!(g1b_level > 0.0))
      return nominal_sq;
    const double base = std::max(nominal_sq, scale * scale * g1b_level);
    if (g1c_perframe) // per-frame version: frame level only, no per-feature excess
      return base;
    if (g1c_shuffle) { // control: this update's boosts, the same values, reassigned at random among its features
      auto sit = shf_boost.find(featid);
      if (sit != shf_boost.end())
        return base + (g1c_innov ? g1c_trust : 1.0) * sit->second;
      if (++shf_fallback == 1 || shf_fallback % 100 == 0)
        std::fprintf(stderr, "[NavCore] G1c shuffle: %ld lookups fell back to the feature's own boost\n", shf_fallback);
    }
    auto it = epi_acc.find(featid);
    if (it == epi_acc.end() || it->second.second < g1b_min_test)
      return base;
    const double S = it->second.first, m = it->second.second;
    if (S / g1b_level > chi2_point(m, g1b_z))
      return base + (g1c_innov ? g1c_trust : 1.0) * scale * scale * std::max(0.0, S / m - g1b_level);
    return base;
  }
  /// L, or the feature's own mean if S/L exceeds the 99% point of chi2(m)
  double g1b_sigma_sq(size_t featid, double nominal_sq) const {
    if (!(g1b_level > 0.0))
      return nominal_sq;
    auto it = epi_acc.find(featid);
    if (it == epi_acc.end() || it->second.second < g1b_min_test)
      return g1b_level;
    const double S = it->second.first, m = it->second.second;
    if (S / g1b_level > chi2_point(m, g1b_z))
      return std::max(g1b_level, S / m);
    return g1b_level;
  }

private:
  NavcoreNoise() {
    if (const char *m = std::getenv("NAVCORE_R_MODE"))
      mode = std::atoi(m);
    if (const char *b = std::getenv("NAVCORE_ORACLE_SCALE"))
      scale = std::atof(b);
    if (mode != 0)
      std::fprintf(stderr, "[NavCore] R mode %d, oracle scale %.3f\n", mode, scale);
    if (const char *v = std::getenv("NAVCORE_EPI_NU0"))
      epi_nu0 = std::atof(v);
    if (const char *v = std::getenv("NAVCORE_ORACLE_LOGSD"))
      oracle_logsd = std::atof(v);
    if (const char *v = std::getenv("NAVCORE_NOISE_SEED"))
      noise_seed = std::strtoull(v, nullptr, 10);
    if (const char *v = std::getenv("NAVCORE_G1C_PERFRAME"))
      g1c_perframe = (v[0] == '1');
    if (mode == 5 && g1c_perframe)
      std::fprintf(stderr, "[NavCore] G1c per-frame: one value per frame, no per-feature excess\n");
    if (const char *v = std::getenv("NAVCORE_G1C_INNOV"))
      g1c_innov = (v[0] == '1');
    if (mode == 5 && g1c_innov && !g1c_perframe)
      std::fprintf(stderr, "[NavCore] G1c trust: boost scaled by the filter residuals (start %.2f, rate %.2f, pooled 20/20, cap 50)\n",
                   g1c_trust, g1c_trust_rate);
    if (const char *v = std::getenv("NAVCORE_G1C_SHUFFLE"))
      g1c_shuffle = (v[0] == '1');
    if (mode == 5 && g1c_shuffle && !g1c_perframe)
      std::fprintf(stderr, "[NavCore] G1c shuffled control: each update's boosts reassigned at random among its features (seed %llu)\n",
                   noise_seed);
    if (const char *v = std::getenv("NAVCORE_VB_RHO"))
      vb_rho = std::atof(v);
    if (const char *v = std::getenv("NAVCORE_VB_ITERS"))
      vb_iters = std::max(1, std::atoi(v));
    if (const char *v = std::getenv("NAVCORE_VB_GATE"))
      vb_gate = (std::string(v) == "fixed") ? 1 : (std::string(v) == "pre") ? 2 : 0;
    if (mode == 8)
      std::fprintf(stderr, "[NavCore] VB: variational Bayes noise scale, one value for all features (forgetting %.3f, %d iterations, clamp %.2f-%.2f px, %s)\n",
                   vb_rho, vb_iters, iae_min, iae_max,
                   vb_gate == 1 ? "gate at the configured noise" : vb_gate == 2 ? "learning from every feature before the gate" : "learning after the gate");
    if (const char *v = std::getenv("NAVCORE_IAE_B"))
      iae_b = std::atof(v);
    if (const char *v = std::getenv("NAVCORE_HUBER_C"))
      huber_c = std::atof(v);
    if (const char *v = std::getenv("NAVCORE_CHANG"))
      chang = (v[0] == '1');
    if (const char *v = std::getenv("NAVCORE_CHANG_M"))
      chang_m = std::atof(v);
    if (mode == 7 && chang)
      std::fprintf(stderr, "[NavCore] Chang: noise inflated until the Mahalanobis distance meets %.2f x the 95%% gate\n", chang_m);
    if (const char *v = std::getenv("NAVCORE_HUBER_NOGATE"))
      huber_nogate = (v[0] == '1');
    if (const char *v = std::getenv("NAVCORE_IAE_ROBUST"))
      iae_robust = (v[0] == '1');
    if (mode == 6 && iae_robust)
      std::fprintf(stderr, "[NavCore] IAE robust: median of the per-feature estimates in each update\n");
    if (mode == 7 && huber_nogate)
      std::fprintf(stderr, "[NavCore] Huber no gate: the weight replaces the chi-square gate\n");
    if (mode == 6)
      std::fprintf(stderr, "[NavCore] IAE: Sage-Husa adaptive noise, one value for all features (b %.3f, clamp %.2f-%.2f px)\n", iae_b,
                   iae_min, iae_max);
    if (mode == 7)
      std::fprintf(stderr, "[NavCore] Huber: per-feature weight from the residual at the configured noise (threshold %.3f)\n", huber_c);
    if (mode == 3 || oracle_logsd > 0.0)
      std::fprintf(stderr, "[NavCore] G1: epi nu0 %.2f, oracle logsd %.3f, noise seed %llu\n", epi_nu0, oracle_logsd, noise_seed);
    if (mode == 5)
      std::fprintf(stderr, "[NavCore] G1c: floor = configured sigma, level quantile %.2f per-feature normalised, flag test 1%%, noise seed %llu\n",
                   g1b_q, noise_seed);
    if (mode == 4)
      std::fprintf(stderr, "[NavCore] G1b: level quantile %.2f, flag test 1%%, min samples %.0f/%.0f, noise seed %llu\n", g1b_q,
                   g1b_min_test, g1b_min_level, noise_seed);
  }
  bool warned = false;
  bool g1c_perframe = false; ///< NAVCORE_G1C_PERFRAME=1: G1c with one value per frame
  bool g1c_innov = false;     ///< NAVCORE_G1C_INNOV=1: improved version (trust factor on the boost)
  double iae_b = 0.98, iae_min = 0.25, iae_max = 10.0, iae_t = -1.0, iae_sum = 0.0, iae_nominal = 1.0;
  int iae_n = 0, iae_k = 0;
  double huber_c = 1.345;
  bool huber_nogate = false; ///< NAVCORE_HUBER_NOGATE=1: fair Huber, the weight replaces the gate
  bool iae_robust = false;   ///< NAVCORE_IAE_ROBUST=1: robust Sage-Husa, median instead of mean
  long huber_kept = 0;
  std::vector<double> iae_vals;
  std::unordered_map<size_t, double> huber_s2;
  void iae_fold() {
    if (iae_n == 0)
      return;
    double v = iae_sum / iae_n;                                               // this update's mean estimate
    if (iae_robust && !iae_vals.empty()) { // robust: median of the per-feature estimates
      const size_t m = iae_vals.size() / 2;
      std::nth_element(iae_vals.begin(), iae_vals.begin() + m, iae_vals.end());
      v = iae_vals[m];
      if (iae_vals.size() % 2 == 0)
        v = 0.5 * (v + *std::max_element(iae_vals.begin(), iae_vals.begin() + m));
      iae_vals.clear();
    }
    const double d = (1.0 - iae_b) / (1.0 - std::pow(iae_b, iae_k + 1));      // Sage-Husa weight
    const double prev = iae_s2 > 0.0 ? iae_s2 : iae_nominal;
    iae_s2 = std::min(iae_max * iae_max, std::max(iae_min * iae_min, (1.0 - d) * prev + d * v));
    iae_k++;
    iae_sum = 0.0;
    iae_n = 0;
    if (iae_k % 200 == 0)
      std::fprintf(stderr, "[NavCore] IAE sigma %.3f px after %d updates\n", std::sqrt(iae_s2), iae_k);
  }
  double vb_rho = 0.98, vb_alpha = -1.0, vb_beta = -1.0; ///< mode 8: forgetting factor and inverse-Gamma posterior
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
  int fb_n = 0;                ///< pooled updates that moved the trust factor
  std::vector<double> fb_flag_e2, fb_flag_boost, fb_rest_e2;
  void g1c_fold() {
    // pooled across frames: an MSCKF update holds only a few features, so wait until both groups have 20
    auto window = [](std::vector<double> &v) {
      if (v.size() > 400)
        v.erase(v.begin(), v.end() - 400);
    };
    window(fb_flag_e2);
    window(fb_flag_boost);
    window(fb_rest_e2);
    if (fb_flag_e2.size() >= 20 && fb_rest_e2.size() >= 20) {
      auto median = [](std::vector<double> v) {
        std::nth_element(v.begin(), v.begin() + v.size() / 2, v.end());
        return v[v.size() / 2];
      };
      const double boost = median(fb_flag_boost);
      if (boost > 0.0) {
        const double r = std::min(1.0, std::max(0.0, (median(fb_flag_e2) - median(fb_rest_e2)) / boost));
        g1c_trust += g1c_trust_rate * (r - g1c_trust);
        if (++fb_n % 25 == 0)
          std::fprintf(stderr, "[NavCore] G1c trust %.3f after %d updates\n", g1c_trust, fb_n);
      }
      fb_flag_e2.clear();
      fb_flag_boost.clear();
      fb_rest_e2.clear();
    }
  }
  std::unordered_map<size_t, std::pair<double, double>> epi_acc; ///< T.4d G1: featid -> (sum of d^2, count)
  double epi_fsum = 0.0;
  int epi_fn = 0;
  std::vector<size_t> epi_frame_ids; ///< T.4d G1b: features seen in stereo this frame
  std::vector<double> epi_frame_d2;   ///< T.4d G1b: their samples this frame
  /// T.4d G1: deterministic N(0,1) per (feature id, noise seed): splitmix64, then Box-Muller
  double unit_normal(size_t featid) const {
    auto mix = [](unsigned long long z) {
      z += 0x9E3779B97F4A7C15ULL;
      z = (z ^ (z >> 30)) * 0xBF58476D1CE4E5B9ULL;
      z = (z ^ (z >> 27)) * 0x94D049BB133111EBULL;
      return z ^ (z >> 31);
    };
    const unsigned long long a = mix(mix((unsigned long long)featid) ^ mix(noise_seed + 0x5851F42D4C957F2DULL));
    const unsigned long long b = mix(a);
    const double u1 = ((a >> 11) + 0.5) / 9007199254740992.0, u2 = ((b >> 11) + 0.5) / 9007199254740992.0;
    return std::sqrt(-2.0 * std::log(u1)) * std::cos(6.283185307179586 * u2);
  }
};


/// NavCore T.4: per-feature gate log (diagnostics only; never changes the filter).
/// Active only when NAVCORE_GATE_LOG is set; writes <that path without .csv><suffix>.
/// kind: 0 = MSCKF, 1 = SLAM update, 2 = SLAM initialisation (gate inside StateHelper; chi2 n/a).
class NavcoreFeatLog {
public:
  explicit NavcoreFeatLog(const char *suffix) {
    const char *p = std::getenv("NAVCORE_GATE_LOG");
    if (p == nullptr || p[0] == '\0')
      return;
    std::string path(p);
    if (path.size() > 4 && path.compare(path.size() - 4, 4, ".csv") == 0)
      path.resize(path.size() - 4);
    path += suffix;
    log = new std::ofstream(path, std::ios::out | std::ios::trunc);
    if (log->is_open()) {
      *log << "timestamp,kind,featid,sigma_true,sigma_used,dof,chi2,threshold,accepted\n" << std::flush;
    } else {
      delete log;
      log = nullptr;
    }
  }
  bool active() const { return log != nullptr; }
  void row(double t, int kind, size_t featid, double nominal_sq, int dof, double chi2, double threshold, bool accepted) {
    if (kind == 0) // improved version: residual feedback for every MSCKF feature, logged or not (no-op when off)
      NavcoreNoise::get().g1c_feedback(featid, dof, chi2, nominal_sq);
    if (log == nullptr)
      return;
    NavcoreNoise &nn = NavcoreNoise::get();
    const double s_true = nn.oracle_sigma ? nn.oracle_sigma(featid) : std::nan("");
    const double s_used = std::sqrt(nn.sigma_sq(featid, nominal_sq));
    *log << std::setprecision(17) << t << "," << kind << "," << featid << "," << std::setprecision(6) << s_true << "," << s_used << ","
         << dof << "," << chi2 << "," << threshold << "," << (accepted ? 1 : 0) << "\n"
         << std::flush;
  }

private:
  std::ofstream *log = nullptr;
};

inline NavcoreFeatLog &navcore_msckf_feat_log() {
  static NavcoreFeatLog l("_feat.csv");
  return l;
}

inline NavcoreFeatLog &navcore_slam_feat_log() {
  static NavcoreFeatLog l("_slam.csv");
  return l;
}

} // namespace ov_msckf

#endif // NAVCORE_NOISE_H

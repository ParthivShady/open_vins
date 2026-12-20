#!/usr/bin/env python3
"""NavCore: Chang (2014) robust Kalman update as the outlier-handling baseline, in place of the gate-free Huber.
G. Chang, "Robust Kalman filtering based on Mahalanobis distance as outlier judging criterion", J. Geodesy 88:391-401.
Run from ~/navcore_ws/src/open_vins on branch navcore_t4, after navcore_baselines2_patch.py (commit your work first):
    python3 scripts/navcore_chang_patch.py
  NAVCORE_CHANG=1 (with mode 7)  per MSCKF feature, the judging index is the squared Mahalanobis distance at the configured
       noise. If it exceeds NAVCORE_CHANG_M (default 1) times the 95% gate, the feature's noise is inflated by the factor
       that brings the index back to that threshold (found by bisection on the eigen-decomposed H P H'), and the feature is
       kept instead of being rejected. Gross outliers end up with almost no weight.
Unset switch: exactly as before. Every edit is anchored; on any mismatch nothing is written."""
import glob, subprocess, sys

H = glob.glob('ov_msckf/src/**/NavcoreNoise.h', recursive=True)
U = 'ov_msckf/src/update/UpdaterMSCKF.cpp'
if len(H) != 1 or not glob.os.path.isfile(U):
    sys.exit(f'expected one NavcoreNoise.h and {U}; found {H}; nothing changed')
H = H[0]
h, u = open(H).read(), open(U).read()
if 'NAVCORE_CHANG' in h:
    sys.exit('already patched (Chang found); nothing changed')
if 'NAVCORE_HUBER_NOGATE' not in h:
    sys.exit('navcore_baselines2_patch.py is not applied; nothing changed')
br = subprocess.run(['git', 'rev-parse', '--abbrev-ref', 'HEAD'], capture_output=True, text=True).stdout.strip()
if br != 'navcore_t4':
    sys.exit(f'on branch {br!r}, expected navcore_t4; nothing changed')
if subprocess.run(['git', 'status', '--porcelain', H, U], capture_output=True, text=True).stdout.strip():
    sys.exit('uncommitted changes in NavcoreNoise.h or UpdaterMSCKF.cpp; commit them first. Nothing changed.')


def rep(s, old, new, what):
    if s.count(old) != 1:
        sys.exit(f'anchor for {what} found {s.count(old)} times (need 1); nothing changed')
    return s.replace(old, new)


h = rep(h, '  bool huber_keeps_gated() const { return mode == 7 && huber_nogate; }\n',
        '  bool huber_keeps_gated() const { return mode == 7 && (huber_nogate || chang); }\n'
        '  /// mode 7 with NAVCORE_CHANG=1: Chang (2014) inflation instead of rejection\n'
        '  bool chang_on() const { return mode == 7 && chang; }\n'
        '  double chang_set(size_t featid, double lam, double nominal_sq) {\n'
        '    const double s2 = lam * nominal_sq;\n'
        '    huber_s2[featid] = s2;\n'
        '    if (lam > 1.0 && (++chang_n == 1 || chang_n % 100 == 0))\n'
        '      std::fprintf(stderr, "[NavCore] Chang inflated %ld features\\n", chang_n);\n'
        '    return s2;\n'
        '  }\n'
        '  bool chang = false;  ///< NAVCORE_CHANG=1\n'
        '  double chang_m = 1.0; ///< NAVCORE_CHANG_M: threshold as a multiple of the 95% gate\n'
        '  long chang_n = 0;\n', 'Chang accessors')
h = rep(h, '    if (const char *v = std::getenv("NAVCORE_HUBER_NOGATE"))\n',
        '    if (const char *v = std::getenv("NAVCORE_CHANG"))\n      chang = (v[0] == \'1\');\n'
        '    if (const char *v = std::getenv("NAVCORE_CHANG_M"))\n      chang_m = std::atof(v);\n'
        '    if (mode == 7 && chang)\n'
        '      std::fprintf(stderr, "[NavCore] Chang: noise inflated until the Mahalanobis distance meets %.2f x the 95%% gate\\n", chang_m);\n'
        '    if (const char *v = std::getenv("NAVCORE_HUBER_NOGATE"))\n', 'settings')
u = rep(u, '        navcore_s2 = NavcoreNoise::get().huber_set((*it2)->featid, navcore_u, _options.sigma_pix_sq);\n',
        '        navcore_s2 = NavcoreNoise::get().huber_set((*it2)->featid, navcore_u, _options.sigma_pix_sq);\n'
        '        if (NavcoreNoise::get().chang_on()) { // NavCore baseline, Chang (2014): inflate the noise until the index meets the gate\n'
        '          const int nr = (int)res.rows();\n'
        '          const double thr = NavcoreNoise::get().chang_m * _options.chi2_multipler *\n'
        '                             (nr < 500 ? chi_squared_table[nr] : boost::math::quantile(boost::math::chi_squared(nr), 0.95));\n'
        '          double lam = 1.0;\n'
        '          if (navcore_u * navcore_u * nr > thr) { // index at the configured noise: u^2 * dof\n'
        '            Eigen::MatrixXd hph = navcore_S0;\n'
        '            hph.diagonal() -= _options.sigma_pix_sq * Eigen::VectorXd::Ones(nr);\n'
        '            Eigen::SelfAdjointEigenSolver<Eigen::MatrixXd> es(hph);\n'
        '            const Eigen::ArrayXd z2 = (es.eigenvectors().transpose() * res).array().square();\n'
        '            const Eigen::ArrayXd ev = es.eigenvalues().array().max(0.0);\n'
        '            double lo = 0.0, hi = std::log(1e10); // index falls as the inflation grows: bisect on its log\n'
        '            for (int i = 0; i < 60; i++) {\n'
        '              const double mid = 0.5 * (lo + hi);\n'
        '              ((z2 / (ev + std::exp(mid) * _options.sigma_pix_sq)).sum() > 0.999 * thr ? lo : hi) = mid;\n'
        '            }\n'
        '            lam = std::exp(hi);\n'
        '          }\n'
        '          navcore_s2 = NavcoreNoise::get().chang_set((*it2)->featid, lam, _options.sigma_pix_sq);\n'
        '        }\n', 'Chang update')
open(H, 'w').write(h)
open(U, 'w').write(u)
print(subprocess.run(['git', 'diff', '--stat', H, U], capture_output=True, text=True).stdout.strip())
print('patched. Next: build ov_msckf')

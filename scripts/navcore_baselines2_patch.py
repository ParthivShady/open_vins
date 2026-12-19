#!/usr/bin/env python3
"""NavCore: fair versions of the two published baselines (audit 10 Nov). Applies on top of navcore_baselines_patch.py.
Run from ~/navcore_ws/src/open_vins on branch navcore_t4 (commit your current work first):
    python3 scripts/navcore_baselines2_patch.py
  NAVCORE_HUBER_NOGATE=1 (with mode 7)  the Huber weight replaces the chi-square gate, as in a Huber M-estimator: a feature
                    the gate would reject is kept and down-weighted instead (its influence stays bounded). The calibrated
                    gated version could not act: every feature it down-weighted was still rejected.
  NAVCORE_IAE_ROBUST=1 (with mode 6)    Sage-Husa takes the median of the per-feature estimates in each update instead of
                    their mean, so a few gross outliers cannot inflate the shared noise.
  Also: the Huber values are cleared at each new update, so no stale value can reach a later SLAM update.
Unset switches: exactly as before (checked by reproducing stored runs). Every edit is anchored; on any mismatch nothing
is written."""
import glob, subprocess, sys

H = glob.glob('ov_msckf/src/**/NavcoreNoise.h', recursive=True)
U = 'ov_msckf/src/update/UpdaterMSCKF.cpp'
if len(H) != 1 or not glob.os.path.isfile(U):
    sys.exit(f'expected one NavcoreNoise.h and {U}; found {H}; nothing changed')
H = H[0]
h, u = open(H).read(), open(U).read()
if 'NAVCORE_HUBER_NOGATE' in h or 'huber_keeps_gated' in u:
    sys.exit('already patched (fair baselines found); nothing changed')
if 'NAVCORE_IAE_B' not in h or 'msckf_feature_begin' not in u:
    sys.exit('the first baselines patch (navcore_baselines_patch.py) is not applied; nothing changed')
br = subprocess.run(['git', 'rev-parse', '--abbrev-ref', 'HEAD'], capture_output=True, text=True).stdout.strip()
if br != 'navcore_t4':
    sys.exit(f'on branch {br!r}, expected navcore_t4; nothing changed')
if subprocess.run(['git', 'status', '--porcelain', H, U], capture_output=True, text=True).stdout.strip():
    sys.exit('uncommitted changes in NavcoreNoise.h or UpdaterMSCKF.cpp; commit them first. Nothing changed.')


def rep(s, old, new, what):
    if s.count(old) != 1:
        sys.exit(f'anchor for {what} found {s.count(old)} times (need 1); nothing changed')
    return s.replace(old, new)


# ---- NavcoreNoise.h ----
h = rep(h, '  bool huber_on() const { return mode == 7; }\n',
        '  bool huber_on() const { return mode == 7; }\n'
        '  /// mode 7 with NAVCORE_HUBER_NOGATE=1: the weight replaces the chi-square gate\n'
        '  bool huber_keeps_gated() const { return mode == 7 && huber_nogate; }\n'
        '  void huber_note_kept() {\n'
        '    if (++huber_kept == 1 || huber_kept % 100 == 0)\n'
        '      std::fprintf(stderr, "[NavCore] Huber kept %ld gate-failing features (weight replaces the gate)\\n", huber_kept);\n'
        '  }\n', 'huber accessors')
h = rep(h, '      iae_fold();\n      iae_t = t;\n',
        '      iae_fold();\n      iae_t = t;\n      huber_s2.clear(); // Huber values belong to one update only\n', 'clear Huber values')
h = rep(h, '    iae_sum += (rr - hph) / dof; // unbiased one-feature estimate of the pixel-noise variance\n',
        '    const double iae_e = (rr - hph) / dof; // unbiased one-feature estimate of the pixel-noise variance\n'
        '    if (iae_robust)\n'
        '      iae_vals.push_back(iae_e);\n'
        '    else\n'
        '      iae_sum += iae_e;\n', 'robust feedback')
h = rep(h, '    const double v = iae_sum / iae_n;                                         // this update\'s mean estimate\n',
        '    double v = iae_sum / iae_n;                                               // this update\'s mean estimate\n'
        '    if (iae_robust && !iae_vals.empty()) { // robust: median of the per-feature estimates\n'
        '      const size_t m = iae_vals.size() / 2;\n'
        '      std::nth_element(iae_vals.begin(), iae_vals.begin() + m, iae_vals.end());\n'
        '      v = iae_vals[m];\n'
        '      if (iae_vals.size() % 2 == 0)\n'
        '        v = 0.5 * (v + *std::max_element(iae_vals.begin(), iae_vals.begin() + m));\n'
        '      iae_vals.clear();\n'
        '    }\n', 'robust fold')
h = rep(h, '    if (const char *v = std::getenv("NAVCORE_HUBER_C"))\n      huber_c = std::atof(v);\n',
        '    if (const char *v = std::getenv("NAVCORE_HUBER_C"))\n      huber_c = std::atof(v);\n'
        '    if (const char *v = std::getenv("NAVCORE_HUBER_NOGATE"))\n      huber_nogate = (v[0] == \'1\');\n'
        '    if (const char *v = std::getenv("NAVCORE_IAE_ROBUST"))\n      iae_robust = (v[0] == \'1\');\n'
        '    if (mode == 6 && iae_robust)\n'
        '      std::fprintf(stderr, "[NavCore] IAE robust: median of the per-feature estimates in each update\\n");\n'
        '    if (mode == 7 && huber_nogate)\n'
        '      std::fprintf(stderr, "[NavCore] Huber no gate: the weight replaces the chi-square gate\\n");\n', 'settings')
h = rep(h, '  double huber_c = 1.345;\n',
        '  double huber_c = 1.345;\n'
        '  bool huber_nogate = false; ///< NAVCORE_HUBER_NOGATE=1: fair Huber, the weight replaces the gate\n'
        '  bool iae_robust = false;   ///< NAVCORE_IAE_ROBUST=1: robust Sage-Husa, median instead of mean\n'
        '  long huber_kept = 0;\n'
        '  std::vector<double> iae_vals;\n', 'members')
# ---- UpdaterMSCKF.cpp ----
u = rep(u, '_options.chi2_multipler * chi2_check, chi2 <= _options.chi2_multipler * chi2_check); // NavCore T.4\n',
        '_options.chi2_multipler * chi2_check,\n'
        '                                 chi2 <= _options.chi2_multipler * chi2_check || NavcoreNoise::get().huber_keeps_gated()); // NavCore T.4\n',
        'gate log')
u = rep(u, '    // Check if we should delete or not\n    if (chi2 > _options.chi2_multipler * chi2_check) {\n',
        '    // Check if we should delete or not\n'
        '    if (chi2 > _options.chi2_multipler * chi2_check && NavcoreNoise::get().huber_keeps_gated()) // NavCore baseline:\n'
        '      NavcoreNoise::get().huber_note_kept();                                                     // weight replaces gate\n'
        '    else if (chi2 > _options.chi2_multipler * chi2_check) {\n', 'gate')
open(H, 'w').write(h)
open(U, 'w').write(u)
print(subprocess.run(['git', 'diff', '--stat', H, U], capture_output=True, text=True).stdout.strip())
print('patched. Next: build ov_msckf')

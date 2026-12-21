/*
 * OpenVINS: An Open Platform for Visual-Inertial Research
 * Copyright (C) 2018-2023 Patrick Geneva
 * Copyright (C) 2018-2023 Guoquan Huang
 * Copyright (C) 2018-2023 OpenVINS Contributors
 * Copyright (C) 2018-2019 Kevin Eckenhoff
 *
 * This program is free software: you can redistribute it and/or modify
 * it under the terms of the GNU General Public License as published by
 * the Free Software Foundation, either version 3 of the License, or
 * (at your option) any later version.
 *
 * This program is distributed in the hope that it will be useful,
 * but WITHOUT ANY WARRANTY; without even the implied warranty of
 * MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
 * GNU General Public License for more details.
 *
 * You should have received a copy of the GNU General Public License
 * along with this program.  If not, see <https://www.gnu.org/licenses/>.
 */

#include "UpdaterMSCKF.h"

#include "UpdaterHelper.h"

#include "feat/Feature.h"
#include "feat/FeatureInitializer.h"
#include "state/State.h"
#include "state/StateHelper.h"
#include "types/LandmarkRepresentation.h"
#include "utils/colors.h"
#include "utils/print.h"
#include "utils/quat_ops.h"

#include <boost/date_time/posix_time/posix_time.hpp>
#include <boost/math/distributions/chi_squared.hpp>
#include <algorithm>
#include <cmath>
#include <cstdlib>
#include <fstream>
#include <iomanip>
#include <vector>

using namespace ov_core;
using namespace ov_type;
#include "NavcoreNoise.h"

using namespace ov_msckf;

UpdaterMSCKF::UpdaterMSCKF(UpdaterOptions &options, ov_core::FeatureInitializerOptions &feat_init_options) : _options(options) {

  // Save our raw pixel noise squared
  _options.sigma_pix_sq = std::pow(_options.sigma_pix, 2);

  // Save our feature initializer
  initializer_feat = std::shared_ptr<ov_core::FeatureInitializer>(new ov_core::FeatureInitializer(feat_init_options));

  // Initialize the chi squared test table with confidence level 0.95
  // https://github.com/KumarRobotics/msckf_vio/blob/050c50defa5a7fd9a04c1eed5687b405f02919b5/src/msckf_vio.cpp#L215-L221
  for (int i = 1; i < 500; i++) {
    boost::math::chi_squared chi_squared_dist(i);
    chi_squared_table[i] = boost::math::quantile(chi_squared_dist, 0.95);
  }
}

namespace {
// ---------------------------------------------------------------------------
// NavCore T.3a: per-update chi-square gate instrumentation.
// Inactive unless the NAVCORE_GATE_LOG environment variable names a CSV path.
// When inactive, nothing below changes filter behaviour (bit-identical).
// exit_code: 0 = no input, 1 = gate rejected all, 2 = empty after compression,
//            3 = normal update, 4 = nothing reached the gate (clean/triangulation)
// ---------------------------------------------------------------------------
std::ofstream *navcore_gate_log() {
  static std::ofstream *log = nullptr;
  static bool init = false;
  if (!init) {
    init = true;
    const char *path = std::getenv("NAVCORE_GATE_LOG");
    if (path != nullptr && path[0] != '\0') {
      log = new std::ofstream(path, std::ios::out | std::ios::trunc);
      if (log->is_open()) {
        *log << "timestamp,n_in,n_after_clean,n_after_tri,n_gate_passed,"
                "ratio_median,ratio_p90,exit_code,pos_cov_trace\n" << std::flush;
      } else {
        delete log;
        log = nullptr;
      }
    }
  }
  return log;
}

double navcore_quantile(std::vector<double> v, double q) {
  if (v.empty())
    return std::nan("");
  size_t k = (size_t)std::floor(q * (double)(v.size() - 1));
  std::nth_element(v.begin(), v.begin() + k, v.end());
  return v[k];
}

struct NavcoreGateRow {
  std::shared_ptr<ov_msckf::State> state;
  std::ofstream *log = nullptr;
  int n_in = 0, n_after_clean = -1, n_after_tri = -1, n_gate_passed = -1;
  int exit_code = 0;
  std::vector<double> ratios;
  ~NavcoreGateRow() {
    if (log == nullptr)
      return;
    std::vector<std::shared_ptr<ov_type::Type>> pos = {state->_imu->p()};
    double tr = ov_msckf::StateHelper::get_marginal_covariance(state, pos).trace();
    *log << std::setprecision(17) << state->_timestamp << "," << n_in << "," << n_after_clean << ","
         << n_after_tri << "," << n_gate_passed << "," << navcore_quantile(ratios, 0.5) << ","
         << navcore_quantile(ratios, 0.9) << "," << exit_code << "," << tr << "\n" << std::flush;
  }
};
} // namespace

void UpdaterMSCKF::update(std::shared_ptr<State> state, std::vector<std::shared_ptr<Feature>> &feature_vec) {

  // NavCore T.3a instrumentation (writes one CSV row on every exit; inactive by default)
  NavcoreGateRow navcore_row;
  navcore_row.state = state;
  navcore_row.log = navcore_gate_log();
  navcore_row.n_in = (int)feature_vec.size();

  // Return if no features
  if (feature_vec.empty())
    return;

  // Start timing
  boost::posix_time::ptime rT0, rT1, rT2, rT3, rT4, rT5;
  rT0 = boost::posix_time::microsec_clock::local_time();

  // 0. Get all timestamps our clones are at (and thus valid measurement times)
  std::vector<double> clonetimes;
  for (const auto &clone_imu : state->_clones_IMU) {
    clonetimes.emplace_back(clone_imu.first);
  }

  // 1. Clean all feature measurements and make sure they all have valid clone times
  auto it0 = feature_vec.begin();
  while (it0 != feature_vec.end()) {

    // Clean the feature
    (*it0)->clean_old_measurements(clonetimes);

    // Count how many measurements
    int ct_meas = 0;
    for (const auto &pair : (*it0)->timestamps) {
      ct_meas += (*it0)->timestamps[pair.first].size();
    }

    // Remove if we don't have enough
    if (ct_meas < 2) {
      (*it0)->to_delete = true;
      it0 = feature_vec.erase(it0);
    } else {
      it0++;
    }
  }
  rT1 = boost::posix_time::microsec_clock::local_time();

  navcore_row.n_after_clean = (int)feature_vec.size(); // NavCore T.3a

  // 2. Create vector of cloned *CAMERA* poses at each of our clone timesteps
  std::unordered_map<size_t, std::unordered_map<double, FeatureInitializer::ClonePose>> clones_cam;
  for (const auto &clone_calib : state->_calib_IMUtoCAM) {

    // For this camera, create the vector of camera poses
    std::unordered_map<double, FeatureInitializer::ClonePose> clones_cami;
    for (const auto &clone_imu : state->_clones_IMU) {

      // Get current camera pose
      Eigen::Matrix<double, 3, 3> R_GtoCi = clone_calib.second->Rot() * clone_imu.second->Rot();
      Eigen::Matrix<double, 3, 1> p_CioinG = clone_imu.second->pos() - R_GtoCi.transpose() * clone_calib.second->pos();

      // Append to our map
      clones_cami.insert({clone_imu.first, FeatureInitializer::ClonePose(R_GtoCi, p_CioinG)});
    }

    // Append to our map
    clones_cam.insert({clone_calib.first, clones_cami});
  }

  // 3. Try to triangulate all MSCKF or new SLAM features that have measurements
  auto it1 = feature_vec.begin();
  while (it1 != feature_vec.end()) {

    // Triangulate the feature and remove if it fails
    bool success_tri = true;
    if (initializer_feat->config().triangulate_1d) {
      success_tri = initializer_feat->single_triangulation_1d(*it1, clones_cam);
    } else {
      success_tri = initializer_feat->single_triangulation(*it1, clones_cam);
    }

    // Gauss-newton refine the feature
    bool success_refine = true;
    if (initializer_feat->config().refine_features) {
      success_refine = initializer_feat->single_gaussnewton(*it1, clones_cam);
    }

    // Remove the feature if not a success
    if (!success_tri || !success_refine) {
      (*it1)->to_delete = true;
      it1 = feature_vec.erase(it1);
      continue;
    }
    it1++;
  }
  rT2 = boost::posix_time::microsec_clock::local_time();

  // Calculate the max possible measurement size
  size_t max_meas_size = 0;
  for (size_t i = 0; i < feature_vec.size(); i++) {
    for (const auto &pair : feature_vec.at(i)->timestamps) {
      max_meas_size += 2 * feature_vec.at(i)->timestamps[pair.first].size();
    }
  }

  // Calculate max possible state size (i.e. the size of our covariance)
  // NOTE: that when we have the single inverse depth representations, those are only 1dof in size
  size_t max_hx_size = state->max_covariance_size();
  for (auto &landmark : state->_features_SLAM) {
    max_hx_size -= landmark.second->size();
  }

  // Large Jacobian and residual of *all* features for this update
  Eigen::VectorXd res_big = Eigen::VectorXd::Zero(max_meas_size);
  Eigen::MatrixXd Hx_big = Eigen::MatrixXd::Zero(max_meas_size, max_hx_size);
  std::unordered_map<std::shared_ptr<Type>, size_t> Hx_mapping;
  std::vector<std::shared_ptr<Type>> Hx_order_big;
  size_t ct_jacob = 0;
  size_t ct_meas = 0;

  navcore_row.n_after_tri = (int)feature_vec.size(); // NavCore T.3a
  { // NavCore control: shuffled boosts, one permutation per update (no-op unless NAVCORE_G1C_SHUFFLE=1)
    std::vector<size_t> navcore_ids;
    for (const auto &navcore_f : feature_vec)
      navcore_ids.push_back(navcore_f->featid);
    NavcoreNoise::get().g1c_shuffle_prepare(navcore_ids);
  }

  // 4. Compute linear system for each feature, nullspace project, and reject
  auto it2 = feature_vec.begin();
  while (it2 != feature_vec.end()) {

    // Convert our feature into our current format
    UpdaterHelper::UpdaterHelperFeature feat;
    feat.featid = (*it2)->featid;
    feat.uvs = (*it2)->uvs;
    feat.uvs_norm = (*it2)->uvs_norm;
    feat.timestamps = (*it2)->timestamps;

    // If we are using single inverse depth, then it is equivalent to using the msckf inverse depth
    feat.feat_representation = state->_options.feat_rep_msckf;
    if (state->_options.feat_rep_msckf == LandmarkRepresentation::Representation::ANCHORED_INVERSE_DEPTH_SINGLE) {
      feat.feat_representation = LandmarkRepresentation::Representation::ANCHORED_MSCKF_INVERSE_DEPTH;
    }

    // Save the position and its fej value
    if (LandmarkRepresentation::is_relative_representation(feat.feat_representation)) {
      feat.anchor_cam_id = (*it2)->anchor_cam_id;
      feat.anchor_clone_timestamp = (*it2)->anchor_clone_timestamp;
      feat.p_FinA = (*it2)->p_FinA;
      feat.p_FinA_fej = (*it2)->p_FinA;
    } else {
      feat.p_FinG = (*it2)->p_FinG;
      feat.p_FinG_fej = (*it2)->p_FinG;
    }

    // Our return values (feature jacobian, state jacobian, residual, and order of state jacobian)
    Eigen::MatrixXd H_f;
    Eigen::MatrixXd H_x;
    Eigen::VectorXd res;
    std::vector<std::shared_ptr<Type>> Hx_order;

    // Get the Jacobian for this feature
    UpdaterHelper::get_feature_jacobian_full(state, feat, H_f, H_x, res, Hx_order);

    // Nullspace project
    UpdaterHelper::nullspace_project_inplace(H_f, H_x, res);

    // NavCore T.4: per-feature noise by whitening after the null-space projection
    // (method doc, Prop. 7). Gate and R_big keep sigma_pix_sq. No-op unless NAVCORE_R_MODE=1.
    {
      NavcoreNoise::get().msckf_feature_begin(state->_timestamp); // NavCore baselines: a new update folds the last one
      double navcore_s2 = NavcoreNoise::get().sigma_sq((*it2)->featid, _options.sigma_pix_sq);
      if (NavcoreNoise::get().vb_fixed_gate()) // NavCore VB variant: the gate keeps the configured noise
        navcore_s2 = _options.sigma_pix_sq;
      if (NavcoreNoise::get().huber_on()) { // NavCore baseline: Huber weight from the residual at the configured noise
        Eigen::MatrixXd navcore_P0 = StateHelper::get_marginal_covariance(state, Hx_order);
        Eigen::MatrixXd navcore_S0 = H_x * navcore_P0 * H_x.transpose();
        navcore_S0.diagonal() += _options.sigma_pix_sq * Eigen::VectorXd::Ones(navcore_S0.rows());
        const double navcore_u = std::sqrt(res.dot(navcore_S0.llt().solve(res)) / std::max(1, (int)res.rows()));
        navcore_s2 = NavcoreNoise::get().huber_set((*it2)->featid, navcore_u, _options.sigma_pix_sq);
        if (NavcoreNoise::get().chang_on()) { // NavCore baseline, Chang (2014): inflate the noise until the index meets the gate
          const int nr = (int)res.rows();
          const double thr = NavcoreNoise::get().chang_m * _options.chi2_multipler *
                             (nr < 500 ? chi_squared_table[nr] : boost::math::quantile(boost::math::chi_squared(nr), 0.95));
          double lam = 1.0;
          if (navcore_u * navcore_u * nr > thr) { // index at the configured noise: u^2 * dof
            Eigen::MatrixXd hph = navcore_S0;
            hph.diagonal() -= _options.sigma_pix_sq * Eigen::VectorXd::Ones(nr);
            Eigen::SelfAdjointEigenSolver<Eigen::MatrixXd> es(hph);
            const Eigen::ArrayXd z2 = (es.eigenvectors().transpose() * res).array().square();
            const Eigen::ArrayXd ev = es.eigenvalues().array().max(0.0);
            double lo = 0.0, hi = std::log(1e10); // index falls as the inflation grows: bisect on its log
            for (int i = 0; i < 60; i++) {
              const double mid = 0.5 * (lo + hi);
              ((z2 / (ev + std::exp(mid) * _options.sigma_pix_sq)).sum() > 0.999 * thr ? lo : hi) = mid;
            }
            lam = std::exp(hi);
          }
          navcore_s2 = NavcoreNoise::get().chang_set((*it2)->featid, lam, _options.sigma_pix_sq);
        }
      }
      if (navcore_s2 != _options.sigma_pix_sq) {
        const double rho = std::sqrt(_options.sigma_pix_sq / navcore_s2);
        H_x *= rho;
        res *= rho;
      }
    }

    /// Chi2 distance check
    Eigen::MatrixXd P_marg = StateHelper::get_marginal_covariance(state, Hx_order);
    Eigen::MatrixXd S = H_x * P_marg * H_x.transpose();
    if (NavcoreNoise::get().vb_pregate()) { // NavCore VB variant: every feature's block feeds the estimate, before the gate
      const double navcore_w2v = _options.sigma_pix_sq / NavcoreNoise::get().sigma_sq(0, _options.sigma_pix_sq);
      Eigen::SelfAdjointEigenSolver<Eigen::MatrixXd> navcore_esv(S / navcore_w2v);
      const Eigen::VectorXd navcore_prv = navcore_esv.eigenvectors().transpose() * res;
      for (int k = 0; k < (int)navcore_prv.size(); k++)
        NavcoreNoise::get().vb_collect(navcore_prv(k) * navcore_prv(k) / navcore_w2v, std::max(0.0, navcore_esv.eigenvalues()(k)));
    }
    S.diagonal() += _options.sigma_pix_sq * Eigen::VectorXd::Ones(S.rows());
    double chi2 = res.dot(S.llt().solve(res));
    NavcoreNoise::get().iae_feedback((*it2)->featid, res.squaredNorm(), S.trace(), (int)res.rows(), _options.sigma_pix_sq); // NavCore baseline

    // Get our threshold (we precompute up to 500 but handle the case that it is more)
    double chi2_check;
    if (res.rows() < 500) {
      chi2_check = chi_squared_table[res.rows()];
    } else {
      boost::math::chi_squared chi_squared_dist(res.rows());
      chi2_check = boost::math::quantile(chi_squared_dist, 0.95);
      PRINT_WARNING(YELLOW "chi2_check over the residual limit - %d\n" RESET, (int)res.rows());
    }

    if (navcore_row.log != nullptr) // NavCore T.3a
      navcore_row.ratios.push_back(chi2 / (_options.chi2_multipler * chi2_check));
    navcore_msckf_feat_log().row(state->_timestamp, 0, (*it2)->featid, _options.sigma_pix_sq, (int)res.rows(), chi2,
                                 _options.chi2_multipler * chi2_check,
                                 chi2 <= _options.chi2_multipler * chi2_check || NavcoreNoise::get().huber_keeps_gated()); // NavCore T.4

    // Check if we should delete or not
    if (chi2 > _options.chi2_multipler * chi2_check && NavcoreNoise::get().huber_keeps_gated()) // NavCore baseline:
      NavcoreNoise::get().huber_note_kept();                                                     // weight replaces gate
    else if (chi2 > _options.chi2_multipler * chi2_check) {
      (*it2)->to_delete = true;
      it2 = feature_vec.erase(it2);
      // PRINT_DEBUG("featid = %d\n", feat.featid);
      // PRINT_DEBUG("chi2 = %f > %f\n", chi2, _options.chi2_multipler*chi2_check);
      // std::stringstream ss;
      // ss << "res = " << std::endl << res.transpose() << std::endl;
      // PRINT_DEBUG(ss.str().c_str());
      continue;
    }

    // We are good!!! Append to our large H vector
    size_t ct_hx = 0;
    for (const auto &var : Hx_order) {

      // Ensure that this variable is in our Jacobian
      if (Hx_mapping.find(var) == Hx_mapping.end()) {
        Hx_mapping.insert({var, ct_jacob});
        Hx_order_big.push_back(var);
        ct_jacob += var->size();
      }

      // Append to our large Jacobian
      Hx_big.block(ct_meas, Hx_mapping[var], H_x.rows(), var->size()) = H_x.block(0, ct_hx, H_x.rows(), var->size());
      ct_hx += var->size();
    }

    // Append our residual and move forward
    res_big.block(ct_meas, 0, res.rows(), 1) = res;
    ct_meas += res.rows();
    it2++;
  }
  rT3 = boost::posix_time::microsec_clock::local_time();
  // NavCore VB variant (pre-gate): learn from this update's features before the early return below, so an update where
  // every feature failed the gate still raises the estimate. The rows were whitened with the value before learning.
  const double navcore_vb_s2g = NavcoreNoise::get().vb_pregate() ? NavcoreNoise::get().sigma_sq(0, _options.sigma_pix_sq) : -1.0;
  const double navcore_vb_pre = NavcoreNoise::get().vb_pregate() ? NavcoreNoise::get().vb_flush(_options.sigma_pix_sq) : -1.0;
  navcore_row.n_gate_passed = (int)feature_vec.size();             // NavCore T.3a
  navcore_row.exit_code = (navcore_row.n_after_tri > 0) ? 1 : 4;   // NavCore T.3a

  // We have appended all features to our Hx_big, res_big
  // Delete it so we do not reuse information
  for (size_t f = 0; f < feature_vec.size(); f++) {
    feature_vec[f]->to_delete = true;
  }

  // Return if we don't have anything and resize our matrices
  if (ct_meas < 1) {
    return;
  }
  assert(ct_meas <= max_meas_size);
  assert(ct_jacob <= max_hx_size);
  res_big.conservativeResize(ct_meas, 1);
  Hx_big.conservativeResize(ct_meas, ct_jacob);

  navcore_row.exit_code = 2; // NavCore T.3a
  const double navcore_r2_all = res_big.squaredNorm(); // NavCore VB baseline: residual energy before the compression
  const int navcore_n_all = (int)res_big.rows();

  // 5. Perform measurement compression
  UpdaterHelper::measurement_compress_inplace(Hx_big, res_big);
  if (Hx_big.rows() < 1) {
    return;
  }
  rT4 = boost::posix_time::microsec_clock::local_time();

  navcore_row.exit_code = 3; // NavCore T.3a

  // Our noise is isotropic, so make it here after our compression
  Eigen::MatrixXd R_big = _options.sigma_pix_sq * Eigen::MatrixXd::Identity(res_big.rows(), res_big.rows());
  if (NavcoreNoise::get().vb_pregate()) { // NavCore VB variant: already learned above; rows whitened with navcore_vb_s2g
    if (navcore_vb_pre > 0.0)
      R_big *= navcore_vb_pre / navcore_vb_s2g;
  } else if (NavcoreNoise::get().vb_on()) { // NavCore baseline: variational Bayes noise scale (Sarkka and Nummenmaa 2009)
    // every row was whitened by sqrt(configured / s2_gate), s2_gate being the shared value the gate used: back to pixels
    const double navcore_s2g = NavcoreNoise::get().vb_fixed_gate() ? _options.sigma_pix_sq : NavcoreNoise::get().sigma_sq(0, _options.sigma_pix_sq);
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

  // 6. With all good features update the state
  StateHelper::EKFUpdate(state, Hx_order_big, Hx_big, res_big, R_big);
  rT5 = boost::posix_time::microsec_clock::local_time();

  // Debug print timing information
  PRINT_ALL("[MSCKF-UP]: %.4f seconds to clean\n", (rT1 - rT0).total_microseconds() * 1e-6);
  PRINT_ALL("[MSCKF-UP]: %.4f seconds to triangulate\n", (rT2 - rT1).total_microseconds() * 1e-6);
  PRINT_ALL("[MSCKF-UP]: %.4f seconds create system (%d features)\n", (rT3 - rT2).total_microseconds() * 1e-6, (int)feature_vec.size());
  PRINT_ALL("[MSCKF-UP]: %.4f seconds compress system\n", (rT4 - rT3).total_microseconds() * 1e-6);
  PRINT_ALL("[MSCKF-UP]: %.4f seconds update state (%d size)\n", (rT5 - rT4).total_microseconds() * 1e-6, (int)res_big.rows());
  PRINT_ALL("[MSCKF-UP]: %.4f seconds total\n", (rT5 - rT1).total_microseconds() * 1e-6);
}

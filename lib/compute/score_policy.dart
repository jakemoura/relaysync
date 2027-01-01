/// Fixed for this RelaySync fork, including background and worker isolates.
/// A restored UI preference must never reactivate score derivation.
const bool kDeriveScores = false;

/// Only a completed band re-derive owns these unversioned trend values.
/// Earlier days without raw samples keep their original data.
const int kScoreFreeSince = 162;
const kRetiredScoreSeries = {
  'readiness', 'readiness_z', 'strain', 'trimp', 'trimp_net', 'quiet_hrr',
  'stress', 'stress_si', 'sleep_need_min',
};

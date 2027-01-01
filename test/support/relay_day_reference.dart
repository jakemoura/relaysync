/// Compare the complete RelaySync day to the original single-device fixture.
/// Remove only the retired outputs from the reference, never from actual data:
/// even a null score key in the result must fail the byte comparison.
Map<String, dynamic> relayDayReference(Map<String, dynamic> original) {
  final expected = Map<String, dynamic>.of(original)
    ..remove('stress')
    ..remove('readiness_absent_diag');
  const retired = {
    'clinical': ['readiness_lnrmssd', 'readiness_composite', 'strain', 'trimp'],
    'absent_notes': ['strain', 'trimp'],
    'series': ['strain_curve'],
    'scalars': [
      'readiness',
      'readiness_z',
      'strain',
      'trimp',
      'stress',
      'stress_si',
    ],
  };
  for (final entry in retired.entries) {
    final section = Map<String, dynamic>.of(
      original[entry.key] as Map<String, dynamic>,
    );
    for (final key in entry.value) {
      section.remove(key);
    }
    expected[entry.key] = section;
  }
  return expected;
}

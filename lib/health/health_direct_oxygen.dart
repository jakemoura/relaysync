part of 'health_export.dart';

void _logOxygen(String status) {
  final line = '[health] oxygen: $status';
  debugPrint(line);
  unawaited(FileLog.write(line));
}

extension on HealthExporter {
  Future<void> _deliverOxygen(
    ExperimentalOxygen source,
    String store,
    Set<String> written,
  ) async {
    const type = HealthPermType.oxygenSaturation;
    final counts = <String, int>{};
    void count(String status) => counts[status] = (counts[status] ?? 0) + 1;
    try {
      // A derive clears the visible nights before its queued read finishes.
      // An unchanged reading won't schedule a second export via onReady.
      if ((source.value.busy || source.value.nights.isEmpty) &&
          !await source.refreshForExport()) {
        count(source.sharing ? 'unavailable' : 'noSharingGrant');
        return;
      }
      counts['nights'] = source.value.nights.length;
      if (source.value.failed) count('unavailable');
      if (!source.sharing) {
        count('noSharingGrant');
        return;
      }
      if (source.value.busy) count('busy');
      for (final day in source.value.nights.keys.toList()) {
        final night = source.value.nights[day];
        final reading = source.reading(day);
        if (reading == null) {
          count(
            night?.pending == true
                ? 'pending'
                : night?.value == null
                ? 'noEvidence'
                : 'notShareable',
          );
          continue;
        }
        final start = localDayStartSec(day);
        if (start == null ||
            reading.endMs > _now().millisecondsSinceEpoch ||
            dayLabelOf(DateTime.fromMillisecondsSinceEpoch(reading.endMs)) !=
                day) {
          count('invalidWake');
          continue;
        }
        // Keep the point on the local wake day even for an evening midpoint.
        // At midnight itself there is no eligible pre-wake instant.
        final last = reading.endMs - 1000;
        final midpoint = ((reading.startMs + reading.endMs) / 2).round();
        final point = midpoint < start * 1000 ? last : math.min(midpoint, last);
        if (point < start * 1000) {
          count('noEligiblePoint');
          continue;
        }
        Future<bool> current() async {
          final choices = await Prefs.readStored([
            kHealthSyncPref,
            oxygenSharingKey,
          ]);
          return choices[kHealthSyncPref] == true &&
              choices[oxygenSharingKey] == reading.consentFrom &&
              await LocalDb.storeIdentity() == store &&
              source.reading(day) == reading;
        }

        final scope = '${type.key}:$day';
        final key = 'health_apple_digest:$scope';
        final sample = {
          ...HealthExporter._nightSample(
            type,
            day,
            reading.percent,
            point,
            point,
          ),
          'method': 'overnight_spo2_v2',
          'source': 'band',
          'deviceFamily': 'gen5',
        };
        // Re-enabling sharing changes authorization, not the measurement.
        final bounds = {'onsetMs': reading.startMs, 'wakeMs': reading.endMs};
        final digest = HealthExporter._nightDigest({...sample, ...bounds});
        sample['consentFrom'] = reading.consentFrom;
        final previous = await LocalDb.getCursor(key);
        final parts = previous?.split(':');
        if (parts != null &&
            (parts.length != 3 ||
                !const {'pending', 'saved'}.contains(parts.first) ||
                (int.tryParse(parts[1]) ?? 0) <= 0)) {
          count('invalidReservation');
          continue;
        }
        // Build 37 hashed the grant that captured the points. After withdrawal
        // only the receipts retain it. Never send that grant to HealthKit.
        final same =
            parts != null &&
            (parts.last == digest ||
                {reading.consentFrom, ...?night?.legacyDigestGrants}.any(
                  (grant) =>
                      parts.last ==
                      HealthExporter._nightDigest({
                        ...sample,
                        'consentFrom': grant,
                        ...bounds,
                      }),
                ));
        if (same && parts.first == 'saved') {
          // Normalize the old receipt before the user can change the grant.
          if (parts.last != digest && await current()) {
            await (await LocalDb.instance).rawUpdate(
              'UPDATE sync_cursor SET value = ? WHERE name = ? AND value = ?',
              ['saved:${parts[1]}:$digest', key, previous],
            );
          }
          count('alreadySaved');
          continue;
        }
        if (!await current()) {
          count('invalidated');
          return;
        }
        final status = await oxygenStatus().timeout(_deleteTimeout);
        if (status != HealthWriteAuth.authorized) {
          count(status.name);
          if (status == HealthWriteAuth.denied && await current()) {
            await _AppleAttempt.denials(store, {type.key: status}, _now());
          }
          return;
        }
        if (_checkLegacyWrites) {
          // The 1.x midpoint can differ, or precede midnight on a short night.
          final dayStart = DateTime.fromMillisecondsSinceEpoch(start * 1000);
          final dayEnd = DateTime(dayStart.year, dayStart.month, dayStart.day + 1);
          final prior = await LegacyIntervals.forMeasurement(
            HealthExporter._appleChannel, type.key, dayStart, dayEnd, _deleteTimeout,
          );
          if (prior == null) {
            count('legacyUnavailable');
            return;
          }
          final onset = DateTime.fromMillisecondsSinceEpoch(reading.startMs);
          if (prior.overlaps(type.key, onset.isBefore(dayStart) ? onset : dayStart, dayEnd)) {
            count('legacyOverlap');
            continue;
          }
          if (!await current()) {
            count('invalidated');
            return;
          }
        }
        final version = same
            ? int.parse(parts[1])
            : math.max(
                _now().millisecondsSinceEpoch,
                parts == null ? 1 : int.parse(parts[1]) + 1,
              );
        final pending = 'pending:$version:$digest';
        final attempt = await _AppleAttempt.quantity(store, day, scope, sample);
        if (attempt == null || attempt.token == null) {
          count('receiptUnavailable');
          continue;
        }
        var reserved = false;
        var dispatched = false;
        try {
          reserved = await attempt.dispatch({key: pending});
          if (!reserved) {
            count('reservationFailed');
            continue;
          }
          final grant = await oxygenStatus().timeout(_deleteTimeout);
          if (grant != HealthWriteAuth.authorized) {
            count(grant.name);
            if (grant == HealthWriteAuth.denied && await current()) {
              await _AppleAttempt.denials(store, {type.key: grant}, _now());
            }
            continue;
          }
          // A prompt, edit, reset or replacement may have invalidated the
          // proof while the channel and durable reservation were pending.
          if (!await source.refreshForExport(day: day) || !await current()) {
            count('invalidated');
            continue;
          }
          dispatched = true;
          count('attempted');
          final reply = await HealthExporter._appleChannel
              .invokeMethod<String>('saveOxygenSaturation', {
                ...sample,
                'version': version,
              })
              .timeout(_deleteTimeout);
          if (reply != 'written') {
            final failure = reply == 'durationRestricted'
                ? AppleSyncStatus.failed
                : _AppleAttempt.unconfirmed(reply);
            count(switch (reply) {
              'durationRestricted' ||
              'invalid' ||
              'disabled' ||
              'unsupported' ||
              'notDetermined' => reply!,
              _ => failure.name,
            });
            await attempt.finish(failure, _now());
            continue;
          }
          count('nativeWritten');
          if (await attempt.confirm(_now(), (tx) async {
            return await tx.rawUpdate(
                  'UPDATE sync_cursor SET value = ? WHERE name = ? AND value = ?',
                  ['saved:$version:$digest', key, pending],
                ) ==
                1;
          })) {
            written.add(day);
            count('acknowledged');
          } else {
            count('confirmationPending');
          }
        } finally {
          if (!dispatched) {
            await attempt.cancelUnsentQuantity(
              previous,
              reserved: reserved ? pending : null,
            );
          }
        }
      }
    } on TimeoutException {
      count('timeout');
    } on PlatformException {
      count('channelUnavailable');
    } on MissingPluginException {
      count('missingPlugin');
    } on DatabaseException {
      count('databaseError');
    } finally {
      _logOxygen('$counts');
    }
  }
}

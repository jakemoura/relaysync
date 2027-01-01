part of 'health_export.dart';

extension on HealthExporter {
  Future<void> _deliverOxygen(
    ExperimentalOxygen source,
    String store,
    Set<String> written,
  ) async {
    const type = HealthPermType.oxygenSaturation;
    try {
      for (final day in source.value.nights.keys.toList()) {
        final reading = source.reading(day);
        if (reading == null ||
            reading.endMs > _now().millisecondsSinceEpoch ||
            dayLabelOf(DateTime.fromMillisecondsSinceEpoch(reading.endMs)) !=
                day) {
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
            reading.startMs,
            reading.endMs,
          ),
          'method': 'overnight_spo2_v2',
          'source': 'band',
          'deviceFamily': 'gen5',
          'consentFrom': reading.consentFrom,
        };
        final digest = HealthExporter._nightDigest(sample);
        final previous = await LocalDb.getCursor(key);
        final parts = previous?.split(':');
        if (parts != null &&
            (parts.length != 3 ||
                !const {'pending', 'saved'}.contains(parts.first) ||
                (int.tryParse(parts[1]) ?? 0) <= 0)) {
          debugPrint('[health] invalid oxygen reservation');
          continue;
        }
        // Changing the method label alone must not create a new Health version.
        final same =
            parts != null &&
            (parts.last == digest ||
                parts.last ==
                    HealthExporter._nightDigest({
                      ...sample,
                      'method': 'overnight_spo2_experimental_v1',
                    }));
        if (same && parts.first == 'saved') continue;
        if (!await current()) return;
        final status = await oxygenStatus().timeout(_deleteTimeout);
        if (status != HealthWriteAuth.authorized) {
          if (status == HealthWriteAuth.denied && await current()) {
            await _AppleAttempt.denials(store, {type.key: status}, _now());
          }
          return;
        }
        final version = same
            ? int.parse(parts[1])
            : math.max(
                _now().millisecondsSinceEpoch,
                parts == null ? 1 : int.parse(parts[1]) + 1,
              );
        final pending = 'pending:$version:$digest';
        final attempt = await _AppleAttempt.quantity(store, day, scope, sample);
        if (attempt == null || attempt.token == null) continue;
        var reserved = false;
        var dispatched = false;
        try {
          reserved = await attempt.dispatch({key: pending});
          if (!reserved ||
              await oxygenStatus().timeout(_deleteTimeout) !=
                  HealthWriteAuth.authorized) {
            continue;
          }
          // A prompt, edit, reset or replacement may have invalidated the
          // proof while the channel and durable reservation were pending.
          await source.refresh();
          if (!await current()) continue;
          dispatched = true;
          final reply = await HealthExporter._appleChannel
              .invokeMethod<String>('saveOxygenSaturation', {
                ...sample,
                'version': version,
              })
              .timeout(_deleteTimeout);
          if (reply != 'written') {
            await attempt.finish(
              reply == 'durationRestricted'
                  ? AppleSyncStatus.failed
                  : _AppleAttempt.unconfirmed(reply),
              _now(),
            );
            continue;
          }
          if (await attempt.confirm(_now(), (tx) async {
            return await tx.rawUpdate(
                  'UPDATE sync_cursor SET value = ? WHERE name = ? AND value = ?',
                  ['saved:$version:$digest', key, pending],
                ) ==
                1;
          })) {
            written.add(day);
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
      debugPrint('[health] oxygen confirmation pending');
    } on PlatformException catch (e) {
      debugPrint('[health] oxygen channel unavailable: ${e.code}');
    } on MissingPluginException {
      debugPrint('[health] oxygen channel not installed');
    } on DatabaseException {
      debugPrint('[health] oxygen receipt unavailable');
    }
  }
}

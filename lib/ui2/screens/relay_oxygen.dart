import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../l10n/app_localizations.dart';
import '../../l10n/date_text.dart';
import '../../state/app_state.dart';
import '../../state/experimental_oxygen.dart';
import '../../state/units_controller.dart';
import '../ui2.dart';
import 'bevel_dashboard.dart' show BevelMetric, BevelPoint, BevelTrend, HistoryWindow;

class RelayOxygen extends StatelessWidget {
  const RelayOxygen({super.key, required this.controller, required this.today, this.window});

  final ExperimentalOxygen controller;
  final String today;
  final HistoryWindow? window;

  @override
  Widget build(BuildContext context) => RelayGlass.page(context, (c) {
    final l = AppLocalizations.of(c)!;
    final paired = c.select<AppState, bool>((app) => app.paired?.generation == 'gen5');
    final p = RelayGlass.of(c);
    final body = F.body.copyWith(color: p.ink2);
    return Scaffold(
      body: SafeArea(
        bottom: window == null,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: S.x4),
          child: Column(
            children: [
              NavBar(l.readinessDetailHistoryTitle),
              Expanded(
                child: ValueListenableBuilder(
                  valueListenable: controller,
                  builder: (_, state, _) {
                    final dates = {
                      today,
                      ...state.nights.keys.where(
                        (date) => date.compareTo(today) < 0 && (window?.contains(date) ?? true),
                      ),
                    }.toList()..sort((a, b) => b.compareTo(a));
                    return ListView(
                      children: [
                        const SizedBox(height: S.x3),
                        window?.picker(c) ?? Text(
                          l.strapOxygenTitle,
                          style: (bigText(c) ? F.head : F.t2).copyWith(
                            color: p.ink,
                          ),
                        ),
                        const SizedBox(height: S.x2),
                        Text(l.relayStrapOxygenMissing, style: body),
                        const SizedBox(height: S.x4),
                        if (paired && state.failed) ...[
                          Text(state.pairingIssue ? l.strapOxygenCheckPair : l.strapOxygenError, style: body),
                          TextButton(
                            onPressed: controller.refresh,
                            child: Text(l.healthTryAgain),
                          ),
                        ],
                        if (!paired)
                          Text(l.strapOxygenPair, style: body)
                        else if (state.busy)
                          Text(l.activityLoading, style: body)
                        else if (!state.failed) ...[
                          if (window case final selected?) selected.ranges(c),
                          BevelTrend([
                            for (final date in dates) BevelPoint(
                              date: DateTime.parse(date),
                              value: state.nights[date]?.value,
                              pending: state.nights[date]?.pending ?? false,
                            ),
                          ], BevelMetric.experimentalOxygen, c.read<UnitsController>(),
                              l.appleOxygenTitle, window: window),
                          for (final date in dates)
                            Padding(
                              padding: const EdgeInsets.only(bottom: S.x3),
                              child: Surface(
                                child: MergeSemantics(
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.stretch,
                                    children: [
                                      Text(
                                        displayDay(date, l),
                                        style: F.head.copyWith(color: p.ink),
                                      ),
                                      if (state.nights[date]?.value
                                          case final value?)
                                        Text(
                                          BevelMetric.formatOxygen(l, value)!,
                                          style: F.t2.copyWith(color: p.ink),
                                        )
                                      else
                                        Text(
                                          state.nights[date]?.pending == true
                                              ? l.relayNightPending
                                              : l.bandFirmwareUnavailable,
                                          style: body,
                                        ),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                        ],
                      ],
                    );
                  },
                ),
              ),
            ],
          ),
        ),
      ),
    );
  });
}

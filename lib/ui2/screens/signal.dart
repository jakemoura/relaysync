import 'dart:io' show Platform;
import 'dart:math' as math;
import 'dart:ui' show ImageFilter;

import 'package:flutter/foundation.dart' show Factory, listEquals;
import 'package:flutter/gestures.dart' show EagerGestureRecognizer, OneSequenceGestureRecognizer;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../../l10n/app_localizations.dart';
import '../ui2.dart';

enum SignalTab { today, history, alarms, settings }

class SignalBar extends StatelessWidget {
  const SignalBar(this.selected, this.onSelect, {super.key});
  final SignalTab selected;
  final ValueChanged<SignalTab> onSelect;

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context)!;
    final p = RelayGlass.of(context);
    final tabs = [
      (l.tabToday, LucideIcons.squareActivity, p.coral),
      (l.readinessDetailHistoryTitle, LucideIcons.history, RelayInk.violet),
      (l.alarmListGroup, LucideIcons.alarmClock, p.hot),
      (l.settingsNavTitle, LucideIcons.settings, RelayInk.blue),
    ];
    if (Platform.isIOS) {
      // Flutter scroll views don't supply UIKit's automatic scroll-edge fade.
      // Fade the content below the lens, not the system material itself.
      return DecoratedBox(
        decoration: BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [p.bg.withValues(alpha: 0), p.bg.withValues(alpha: .32), p.bg],
            stops: const [0, .44, 1],
          ),
        ),
        child: SizedBox(
          height: 62 + math.max(24, MediaQuery.viewPaddingOf(context).bottom),
          child: _SystemTabs(
            labels: [for (final tab in tabs) tab.$1],
            selected: selected,
            dark: p.dark,
            tint: p.on(tabs[selected.index].$3),
            onSelect: onSelect,
          ),
        ),
      );
    }
    Widget item(SignalTab tab) {
      final (label, icon, accent) = tabs[tab.index];
      final active = tab == selected;
      final tint = p.on(accent);
      final color = active ? tint : p.ink2;
      return Expanded(
        child: Semantics(
          selected: active,
          child: Pressable(
            semanticLabel: label,
            onTap: active ? null : () => onSelect(tab),
            child: ExcludeSemantics(
              child: Tooltip(
                message: label,
                child: Container(
                  width: double.infinity,
                  constraints: const BoxConstraints(minHeight: 54),
                  padding: const EdgeInsets.symmetric(vertical: S.x1),
                  decoration: BoxDecoration(
                    borderRadius: R.rPill,
                    color: active ? tint.withValues(alpha: .10) : null,
                    border: active && p.contrastMode ? Border.all(color: tint) : null,
                  ),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Icon(icon, size: 22, color: color),
                      if (!bigText(context))
                        Text(
                          label,
                          textAlign: TextAlign.center,
                          style: F.cap.copyWith(
                            color: color,
                            fontWeight: active ? FontWeight.w700 : FontWeight.w500,
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      );
    }

    return SafeArea(
      top: false,
      minimum: const EdgeInsets.fromLTRB(S.x5, S.x1, S.x5, S.x2),
      child: Center(
        heightFactor: 1,
        child: ClipRRect(
          borderRadius: R.rPill,
          child: BackdropFilter(
            enabled: !p.contrastMode,
            filter: ImageFilter.blur(sigmaX: 16, sigmaY: 16),
            child: Container(
              constraints: const BoxConstraints(maxWidth: 600),
              padding: const EdgeInsets.all(S.x1),
              decoration: BoxDecoration(
                color: p.contrastMode ? p.card : p.frost,
                borderRadius: R.rPill,
                border: Border.all(color: p.line),
              ),
              child: Row(children: SignalTab.values.map(item).toList()),
            ),
          ),
        ),
      ),
    );
  }
}

class _SystemTabs extends StatefulWidget {
  const _SystemTabs({
    required this.labels,
    required this.selected,
    required this.dark,
    required this.tint,
    required this.onSelect,
  });

  final List<String> labels;
  final SignalTab selected;
  final bool dark;
  final Color tint;
  final ValueChanged<SignalTab> onSelect;

  @override
  State<_SystemTabs> createState() => _SystemTabsState();
}

class _SystemTabsState extends State<_SystemTabs> {
  static const _type = 'relaysync/tabs';
  MethodChannel? _channel;

  Map<String, Object> get _configuration => {
    'labels': widget.labels,
    'selected': widget.selected.index,
    'dark': widget.dark,
    'tint': widget.tint.toARGB32(),
  };

  void _created(int id) {
    final channel = _channel = MethodChannel('$_type/$id');
    channel.setMethodCallHandler((call) async {
      if (call.method != 'select') throw MissingPluginException(call.method);
      final index = call.arguments;
      if (index is! int || index < 0 || index >= SignalTab.values.length) {
        throw PlatformException(code: 'invalid_tab');
      }
      if (mounted) widget.onSelect(SignalTab.values[index]);
    });
    channel.invokeMethod<void>('update', _configuration);
  }

  @override
  void didUpdateWidget(_SystemTabs oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.selected != oldWidget.selected || widget.dark != oldWidget.dark ||
        widget.tint != oldWidget.tint || !listEquals(widget.labels, oldWidget.labels)) {
      _channel?.invokeMethod<void>('update', _configuration);
    }
  }

  @override
  void dispose() {
    _channel?.setMethodCallHandler(null);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => UiKitView(
    viewType: _type,
    creationParamsCodec: const StandardMessageCodec(),
    creationParams: _configuration,
    onPlatformViewCreated: _created,
    gestureRecognizers: {
      Factory<OneSequenceGestureRecognizer>(EagerGestureRecognizer.new),
    },
  );
}

class SignalMark extends CustomPainter {
  const SignalMark(this.color);
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.scale(size.width / 44, size.height / 32);
    final stroke = Paint()
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round
      ..strokeWidth = 4.6
      ..color = color;
    canvas.drawPath(
      Path()
        ..moveTo(3, 21)
        ..lineTo(12, 7)
        ..quadraticBezierTo(15, 3, 18, 7)
        ..lineTo(26, 20)
        ..quadraticBezierTo(29, 25, 32, 20)
        ..lineTo(40, 8),
      stroke,
    );
    canvas.drawPath(
      Path()
        ..moveTo(17, 16)
        ..lineTo(24, 5)
        ..quadraticBezierTo(26, 2, 29, 4),
      stroke,
    );
    canvas.drawPath(
      Path()
        ..moveTo(5, 27)
        ..lineTo(13, 15)
        ..quadraticBezierTo(15, 12, 17, 15)
        ..lineTo(25, 27)
        ..quadraticBezierTo(28, 31, 31, 27)
        ..lineTo(41, 12),
      stroke..color = color.withValues(alpha: .52),
    );
  }

  @override
  bool shouldRepaint(SignalMark old) => color != old.color;
}

class SignalStrap extends CustomPainter {
  const SignalStrap();

  @override
  void paint(Canvas canvas, Size size) {
    canvas.scale(size.width / 140, size.height / 140);
    canvas.translate(70, 70);
    canvas.rotate(24 * math.pi / 180);
    canvas.translate(-70, -70);
    const gradient = LinearGradient(
      begin: Alignment.topLeft,
      end: Alignment(.7, 1),
      colors: RelayInk.strap,
      stops: [0, .09, .38, .7, 1],
    );
    void layer(Rect rect, double radius, Color rim) {
      final shape = RRect.fromRectAndRadius(rect, Radius.circular(radius));
      canvas.drawRRect(shape, Paint()..shader = gradient.createShader(rect));
      canvas.drawRRect(
        shape,
        Paint()
          ..style = PaintingStyle.stroke
          ..color = rim
          ..strokeWidth = 2,
      );
    }

    layer(const Rect.fromLTWH(29, 7, 82, 126), 29, RelayInk.strap.first);
    layer(const Rect.fromLTWH(24, 38, 92, 61), 13, RelayInk.ground);
    layer(const Rect.fromLTWH(28, 39, 84, 53), 9, RelayInk.strap.first);
    canvas.drawLine(
      const Offset(34, 83),
      const Offset(106, 83),
      Paint()
        ..color = RelayInk.strap.first
        ..strokeWidth = 2,
    );
  }

  @override
  bool shouldRepaint(SignalStrap old) => false;
}

class SignalSky extends StatelessWidget {
  const SignalSky({super.key, required this.child, this.dawn = false, this.landscape = true});
  final Widget child;
  final bool dawn;
  final bool landscape;

  @override
  Widget build(BuildContext context) => RelayGlass.page(
    context,
    (c) => ClipRRect(
      borderRadius: R.rXl,
      child: ColoredBox(
        color: dawn ? RelayInk.dawn : RelayInk.night,
        child: Stack(
          children: [
            if (landscape && !MediaQuery.highContrastOf(c))
              Positioned.fill(
                child: IgnorePointer(
                  child: RepaintBoundary(child: CustomPaint(painter: _Horizon(dawn, bigText(c)))),
                ),
              ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: S.x4, vertical: S.x2),
              child: child,
            ),
          ],
        ),
      ),
    ),
    night: true,
  );
}

class _Horizon extends CustomPainter {
  const _Horizon(this.dawn, this.dim);
  final bool dawn, dim;

  @override
  void paint(Canvas canvas, Size size) {
    final colors = dawn ? RelayInk.sunrise : RelayInk.moonlight;
    final base = colors[3];
    final height = math.min(size.height, 142.0);
    canvas.save();
    canvas.scale(size.width / 356, height / 142);
    const sky = Rect.fromLTWH(0, 0, 356, 142);
    final brush = Paint();
    canvas.drawRect(
      sky,
      Paint()
        ..shader = RadialGradient(
          center: const Alignment(.56, .08),
          radius: .70,
          colors: colors.take(4).toList(),
          stops: const [0, .18, .56, 1],
        ).createShader(const Rect.fromLTWH(0, -101, 356, 330)),
    );
    if (dawn) {
      canvas.drawCircle(const Offset(277, 69), 24, brush..color = colors.last);
      canvas.drawPath(
        Path()
          ..moveTo(138, 69)
          ..lineTo(351, 69)
          ..moveTo(151, 72)
          ..lineTo(330, 72),
        Paint()
          ..style = PaintingStyle.stroke
          ..color = colors.first.withValues(alpha: .5),
      );
    } else {
      for (var i = 0; i < 58; i++) {
        canvas.drawCircle(
          Offset(104 + i * 103 % 249.0, (i * i * 3 + i * 13) % 82.0),
          const [.4, .7, .45, 1.0][i % 4],
          brush..color = C.white.withValues(alpha: .3 + .11 * (i % 6)),
        );
      }
      canvas.drawPath(
        Path()
          ..moveTo(203, 27)
          ..lineTo(204, 31)
          ..lineTo(208, 32)
          ..lineTo(204, 33)
          ..lineTo(203, 37)
          ..lineTo(202, 33)
          ..lineTo(198, 32)
          ..lineTo(202, 31)
          ..close(),
        brush..color = C.white,
      );
      canvas.drawPath(
        Path()
          ..moveTo(281, 25)
          ..arcToPoint(
            const Offset(296, 52),
            radius: const Radius.circular(19),
            largeArc: true,
            clockwise: false,
          )
          ..arcToPoint(const Offset(281, 25), radius: const Radius.circular(17)),
        brush..color = colors.last,
      );
    }
    void ridge(Path line, Color color) {
      canvas.drawPath(
        line
          ..lineTo(356, 142)
          ..lineTo(0, 142)
          ..close(),
        brush..color = color,
      );
    }

    ridge(
      Path()
        ..moveTo(0, 110)
        ..lineTo(73, 93)
        ..lineTo(140, 92)
        ..lineTo(175, 74)
        ..lineTo(193, 78)
        ..lineTo(219, 67)
        ..lineTo(238, 75)
        ..lineTo(260, 72)
        ..lineTo(278, 82)
        ..lineTo(309, 63)
        ..lineTo(328, 70)
        ..lineTo(356, 60),
      colors[4],
    );
    ridge(
      Path()
        ..moveTo(0, 100)
        ..lineTo(61, 80)
        ..lineTo(101, 79)
        ..lineTo(151, 94)
        ..lineTo(192, 83)
        ..lineTo(208, 86)
        ..lineTo(246, 77)
        ..lineTo(263, 85)
        ..lineTo(291, 90)
        ..lineTo(321, 83)
        ..lineTo(356, 74),
      colors[5],
    );
    ridge(
      Path()
        ..moveTo(0, 110)
        ..quadraticBezierTo(84, 83, 128, 94)
        ..quadraticBezierTo(172, 105, 217, 105)
        ..quadraticBezierTo(244, 105, 283, 91)
        ..quadraticBezierTo(322, 77, 356, 85),
      colors[6],
    );
    ridge(
      Path()
        ..moveTo(0, 100)
        ..quadraticBezierTo(63, 77, 164, 103)
        ..quadraticBezierTo(265, 129, 303, 109)
        ..lineTo(356, 95),
      base,
    );
    canvas.drawRect(
      sky,
      Paint()
        ..shader = LinearGradient(
          colors: [
            base,
            base.withValues(alpha: .74),
            base.withValues(alpha: dim ? .80 : 0),
          ],
          stops: const [0, .43, .73],
        ).createShader(sky),
    );
    canvas.drawRect(
      sky,
      Paint()
        ..shader = LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [base.withValues(alpha: 0), base],
          stops: const [.6, 1],
        ).createShader(sky),
    );
    canvas.restore();
  }

  @override
  bool shouldRepaint(_Horizon old) => old.dawn != dawn || old.dim != dim;
}

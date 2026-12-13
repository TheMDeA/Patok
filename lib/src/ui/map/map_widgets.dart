import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:geolocator/geolocator.dart';
import 'package:maplibre_gl/maplibre_gl.dart';
import 'package:material_ui/material_ui.dart';

import '../../formatters.dart';
import '../../models.dart';
import '../../theme.dart';
import '../app_scope.dart';

/// Bottom GPS status bar listening directly to notifiers so fixes never rebuild
/// the whole map screen.
class GpsBar extends StatefulWidget {
  const GpsBar({
    super.key,
    required this.coordText,
    required this.position,
    required this.satellites,
    required this.busy,
    this.status,
    required this.visible,
  });

  final ValueNotifier<String> coordText;
  final ValueNotifier<Position?> position;
  final ValueNotifier<(int, int)?> satellites;
  final bool busy;
  final String? status;
  final ValueNotifier<bool> visible;

  @override
  State<GpsBar> createState() => _GpsBarState();
}

class _GpsBarState extends State<GpsBar> {
  Timer? _ageTimer;

  @override
  void initState() {
    super.initState();
    widget.visible.addListener(_syncAgeTimer);
    _syncAgeTimer();
  }

  void _syncAgeTimer() {
    if (widget.visible.value) {
      _ageTimer ??= Timer.periodic(const Duration(seconds: 5), (_) {
        if (mounted && widget.position.value != null) setState(() {});
      });
    } else {
      _ageTimer?.cancel();
      _ageTimer = null;
    }
  }

  @override
  void dispose() {
    widget.visible.removeListener(_syncAgeTimer);
    _ageTimer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: Listenable.merge([
        widget.coordText,
        widget.position,
        widget.satellites,
      ]),
      builder: (context, _) {
        final textTheme = Theme.of(context).textTheme;
        final pos = widget.position.value;
        final stats = <String>[];
        if (pos != null) {
          stats.add('ELEV ${pos.altitude.toStringAsFixed(0)}m');
          final vAcc = pos.altitudeAccuracy;
          final vTxt = pos.hasAltitudeAccuracy && vAcc.isFinite
              ? ' V±${vAcc.toStringAsFixed(0)}m'
              : '';
          stats.add('H±${pos.accuracy.toStringAsFixed(0)}m$vTxt');
          final sat = widget.satellites.value;
          if (sat != null) stats.add('SAT ${sat.$1}/${sat.$2}');
          final kmh = pos.speed * 3.6;
          if (kmh.isFinite && kmh >= 0.5) {
            stats.add('${kmh.toStringAsFixed(0)} km/h');
          }
          final age = DateTime.now().difference(pos.timestamp);
          stats.add(_formatAge(age));
        }
        return Container(
          width: double.infinity,
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
          decoration: BoxDecoration(
            color: PatokTheme.surface.withValues(alpha: 0.92),
            borderRadius: BorderRadius.circular(14),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  if (widget.busy)
                    const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  else
                    const Icon(Icons.place, color: PatokTheme.accent, size: 18),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      widget.status ?? widget.coordText.value,
                      style: textTheme.bodyMedium?.copyWith(
                        fontFamily: 'monospace',
                        fontFamilyFallback: const ['monospace'],
                      ),
                    ),
                  ),
                  IconButton(
                    icon: const Icon(Icons.copy, size: 18),
                    color: PatokTheme.onSurfaceDim,
                    tooltip: 'Copy coordinates',
                    constraints: const BoxConstraints(),
                    padding: EdgeInsets.zero,
                    onPressed: () {
                      Clipboard.setData(
                        ClipboardData(text: widget.coordText.value),
                      );
                      ScaffoldMessenger.of(context).showSnackBar(
                        const SnackBar(
                          content: Text('Coordinates copied'),
                          duration: Duration(seconds: 1),
                        ),
                      );
                    },
                  ),
                ],
              ),
              if (stats.isNotEmpty) ...[
                const SizedBox(height: 4),
                Text(
                  stats.join(' · '),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: textTheme.bodySmall?.copyWith(
                    color: PatokTheme.onSurfaceDim,
                    fontFamily: 'monospace',
                    fontFamilyFallback: const ['monospace'],
                  ),
                ),
              ],
            ],
          ),
        );
      },
    );
  }

  String _formatAge(Duration age) {
    if (age.inSeconds < 10) return 'now';
    if (age.inMinutes < 1) return '${age.inSeconds}s ago';
    if (age.inHours < 1) return '${age.inMinutes}m ago';
    return '${age.inHours}h ago';
  }
}

/// Center crosshair for precision placement and point-pick modes.
class Crosshair extends StatelessWidget {
  const Crosshair({super.key});

  @override
  Widget build(BuildContext context) {
    return CustomPaint(
      size: const Size(72, 72),
      painter: _CrosshairPainter(),
    );
  }
}

class _CrosshairPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final c = size.center(Offset.zero);
    final paint = Paint()
      ..color = PatokTheme.accent
      ..strokeWidth = 2.5
      ..style = PaintingStyle.stroke;
    canvas.drawCircle(c, 22, paint);
    canvas.drawLine(c + const Offset(-30, 0), c + const Offset(-14, 0), paint);
    canvas.drawLine(c + const Offset(14, 0), c + const Offset(30, 0), paint);
    canvas.drawLine(c + const Offset(0, -30), c + const Offset(0, -14), paint);
    canvas.drawLine(c + const Offset(0, 14), c + const Offset(0, 30), paint);
    canvas.drawCircle(c, 3, Paint()..color = PatokTheme.accent);
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}

/// Dynamic scale bar computed from meters-per-pixel.
class ScaleBar extends StatelessWidget {
  const ScaleBar({super.key, required this.metersPerPx});
  final ValueNotifier<double> metersPerPx;

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<double>(
      valueListenable: metersPerPx,
      builder: (context, mpp, _) {
        if (!mpp.isFinite || mpp <= 0) return const SizedBox.shrink();
        final raw = mpp * 90;
        final exp = (math.log(raw) / math.ln10).floor();
        final base = math.pow(10, exp).toDouble();
        var nice = base;
        for (final m in [5, 2, 1]) {
          if (m * base <= raw) {
            nice = m * base;
            break;
          }
        }
        final px = (nice / mpp).clamp(28.0, 220.0);
        final label = nice >= 1000
            ? '${_trimNum(nice / 1000)} km'
            : '${_trimNum(nice)} m';
        return Container(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
          decoration: BoxDecoration(
            color: PatokTheme.surface.withValues(alpha: 0.85),
            borderRadius: BorderRadius.circular(8),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                label,
                style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      fontFamily: 'monospace',
                      fontFamilyFallback: const ['monospace'],
                    ),
              ),
              const SizedBox(height: 2),
              Container(
                width: px,
                height: 4,
                decoration: BoxDecoration(
                  border: Border(
                    left: BorderSide(color: PatokTheme.onBg, width: 2),
                    right: BorderSide(color: PatokTheme.onBg, width: 2),
                    bottom: BorderSide(color: PatokTheme.onBg, width: 2),
                  ),
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  String _trimNum(double v) =>
      v == v.roundToDouble() ? v.toStringAsFixed(0) : v.toStringAsFixed(1);
}

/// Bottom measurement summary & action bar.
class MeasurePanel extends StatelessWidget {
  const MeasurePanel({
    super.key,
    required this.lengthMeters,
    required this.areaSqMeters,
    required this.points,
    required this.onUndo,
    required this.onSave,
    required this.onClose,
  });

  final double lengthMeters;
  final double areaSqMeters;
  final List<LatLng> points;
  final VoidCallback onUndo;
  final VoidCallback onSave;
  final VoidCallback onClose;

  int get pointCount => points.length;

  List<double> get _legs => [
        for (var i = 1; i < points.length; i++)
          Geolocator.distanceBetween(
            points[i - 1].latitude,
            points[i - 1].longitude,
            points[i].latitude,
            points[i].longitude,
          ),
      ];

  @override
  Widget build(BuildContext context) {
    final legs = _legs;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: PatokTheme.surface.withValues(alpha: 0.95),
        borderRadius: BorderRadius.circular(16),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Text(
                'Distance: ${formatLength(lengthMeters)}',
                style: Theme.of(context).textTheme.titleMedium,
              ),
              const Spacer(),
              IconButton(onPressed: onClose, icon: const Icon(Icons.close)),
            ],
          ),
          if (areaSqMeters > 0)
            Text(
              'Area: ${formatArea(areaSqMeters)}',
              style: Theme.of(context).textTheme.titleMedium?.copyWith(
                    color: PatokTheme.accent,
                  ),
            ),
          Text(
            '$pointCount point(s) — tap map to add',
            style: Theme.of(context).textTheme.bodySmall,
          ),
          if (legs.isNotEmpty)
            Theme(
              data: Theme.of(context).copyWith(
                dividerColor: Colors.transparent,
              ),
              child: ExpansionTile(
                tilePadding: EdgeInsets.zero,
                title: Text(
                  'Legs (${legs.length})',
                  style: Theme.of(context).textTheme.bodySmall,
                ),
                children: [
                  for (var i = 0; i < legs.length; i++)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 2),
                      child: Row(
                        children: [
                          Text(
                            '${i + 1} → ${i + 2}',
                            style: Theme.of(context).textTheme.bodySmall,
                          ),
                          const Spacer(),
                          Text(
                            formatLength(legs[i]),
                            style: Theme.of(context).textTheme.bodySmall,
                          ),
                        ],
                      ),
                    ),
                ],
              ),
            ),
          const SizedBox(height: 8),
          Row(
            children: [
              OutlinedButton.icon(
                onPressed: pointCount > 0 ? onUndo : null,
                icon: const Icon(Icons.undo),
                label: const Text('Undo'),
              ),
              const SizedBox(width: 8),
              FilledButton.icon(
                onPressed: pointCount >= 2 ? onSave : null,
                icon: const Icon(Icons.save),
                label: const Text('Save'),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

/// High-detail re-render request for one visible page region.
class DetailTarget {
  DetailTarget({
    required this.map,
    required this.page,
    required this.minLon,
    required this.minLat,
    required this.maxLon,
    required this.maxLat,
    required this.targetWidthPx,
  });

  final GeoMap map;
  final GeoMapPage page;
  final double minLon;
  final double minLat;
  final double maxLon;
  final double maxLat;
  final double targetWidthPx;
}

/// Live track-recording pill shown below the map top bar while recording.
class RecPill extends StatefulWidget {
  const RecPill({super.key, required this.onTap, required this.visible});
  final VoidCallback? onTap;
  final ValueNotifier<bool> visible;

  @override
  State<RecPill> createState() => _RecPillState();
}

class _RecPillState extends State<RecPill> {
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    widget.visible.addListener(_syncTimer);
    _syncTimer();
  }

  void _syncTimer() {
    if (widget.visible.value) {
      _timer ??= Timer.periodic(const Duration(seconds: 1), (_) {
        if (mounted) setState(() {});
      });
    } else {
      _timer?.cancel();
      _timer = null;
    }
  }

  @override
  void dispose() {
    widget.visible.removeListener(_syncTimer);
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final recorder = AppScope.of(context).trackRecorder;
    final e = recorder.elapsed;
    final mm = e.inMinutes.toString().padLeft(2, '0');
    final ss = (e.inSeconds % 60).toString().padLeft(2, '0');
    return GestureDetector(
      onTap: widget.onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
        decoration: BoxDecoration(
          color: PatokTheme.surface.withValues(alpha: 0.92),
          borderRadius: BorderRadius.circular(20),
          border: Border.all(color: Colors.redAccent.withValues(alpha: 0.6)),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 10,
              height: 10,
              decoration: const BoxDecoration(
                color: Colors.redAccent,
                shape: BoxShape.circle,
              ),
            ),
            const SizedBox(width: 8),
            Text(
              'REC $mm:$ss • ${recorder.pointCount.value} pts',
              style: const TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

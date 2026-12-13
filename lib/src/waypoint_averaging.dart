import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:geolocator/geolocator.dart';

import 'services.dart';

/// Result of averaging GPS fixes while stationary.
class AverageResult {
  const AverageResult({
    required this.longitude,
    required this.latitude,
    required this.fixCount,
    required this.precisionMeters,
  });
  final double longitude;
  final double latitude;
  final int fixCount;

  /// RMS spread of the fixes around the mean — the "±" figure.
  final double precisionMeters;
}

/// Pure averaging math: mean position + RMS spread. Testable without GPS.
AverageResult computeAverage(List<Position> fixes) {
  if (fixes.isEmpty) {
    throw ArgumentError('fixes must not be empty');
  }
  var lonSum = 0.0;
  var latSum = 0.0;
  for (final p in fixes) {
    lonSum += p.longitude;
    latSum += p.latitude;
  }
  final lon = lonSum / fixes.length;
  final lat = latSum / fixes.length;
  var sqSum = 0.0;
  for (final p in fixes) {
    final d = Geolocator.distanceBetween(lat, lon, p.latitude, p.longitude);
    sqSum += d * d;
  }
  return AverageResult(
    longitude: lon,
    latitude: lat,
    fixCount: fixes.length,
    precisionMeters: math.sqrt(sqSum / fixes.length),
  );
}

/// Collects 1Hz GPS fixes while the user stands still and maintains a
/// running average. Uses a time-based stream (no distance filter) — the
/// app's main stream goes quiet when stationary.
class WaypointAverager {
  WaypointAverager(this._locationService);
  final LocationService _locationService;

  final ValueNotifier<int> fixCount = ValueNotifier(0);
  final ValueNotifier<AverageResult?> average = ValueNotifier(null);
  final ValueNotifier<String?> error = ValueNotifier(null);

  StreamSubscription<Position>? _sub;
  final List<Position> _fixes = [];
  bool _starting = false;
  bool _disposed = false;

  // Online Welford variance in local tangent-plane meters around the first
  // fix: immune to catastrophic cancellation if the first fix is a cold-start
  // outlier, and O(1) per fix.
  double _lonSum = 0;
  double _latSum = 0;
  double? _originLon;
  double? _originLat;
  double _mPerDegLat = 111132.954;
  double _mPerDegLon = 111319.49;
  double _meanX = 0;
  double _meanY = 0;
  double _m2X = 0;
  double _m2Y = 0;

  bool get isRunning => _sub != null;

  Future<void> start() async {
    if (isRunning || _starting || _disposed) return;
    _starting = true;
    try {
      if (!await _locationService.ensurePermission()) {
        throw StateError('Location permission denied');
      }
      if (_disposed) return;
      _fixes.clear();
      _resetAccumulators();
      fixCount.value = 0;
      average.value = null;
      error.value = null;
      _sub = _locationService.rawPositionStream().listen(
        (p) {
          _fixes.add(p);
          final n = _fixes.length;
          _lonSum += p.longitude;
          _latSum += p.latitude;
          if (_originLon == null) {
            _originLon = p.longitude;
            _originLat = p.latitude;
            final latStep = _originLat! > 89 ? -0.0001 : 0.0001;
            _mPerDegLat = Geolocator.distanceBetween(
                  _originLat!,
                  _originLon!,
                  _originLat! + latStep,
                  _originLon!,
                ) /
                0.0001;
            _mPerDegLon = Geolocator.distanceBetween(
                  _originLat!,
                  _originLon!,
                  _originLat!,
                  _originLon! + 0.0001,
                ) /
                0.0001;
          }
          final dx = (p.longitude - _originLon!) * _mPerDegLon;
          final dy = (p.latitude - _originLat!) * _mPerDegLat;
          final dMeanX = dx - _meanX;
          _meanX += dMeanX / n;
          _m2X += dMeanX * (dx - _meanX);
          final dMeanY = dy - _meanY;
          _meanY += dMeanY / n;
          _m2Y += dMeanY * (dy - _meanY);

          fixCount.value = n;
          average.value = AverageResult(
            longitude: _lonSum / n,
            latitude: _latSum / n,
            fixCount: n,
            precisionMeters: math.sqrt(math.max(0.0, (_m2X + _m2Y) / n)),
          );
        },
        onError: (Object e) {
          // The platform stream died (e.g. permission revoked): stop
          // collecting, surface the issue, and keep collected fixes so stop()
          // can still average what was collected.
          _sub?.cancel();
          _sub = null;
          if (!_disposed) {
            error.value = 'GPS stream interrupted — you can still save collected fixes.';
          }
        },
      );
    } finally {
      _starting = false;
    }
  }

  void _resetAccumulators() {
    _lonSum = 0;
    _latSum = 0;
    _originLon = null;
    _originLat = null;
    _meanX = 0;
    _meanY = 0;
    _m2X = 0;
    _m2Y = 0;
  }

  /// Stops and returns the averaged result, or null when too few fixes.
  AverageResult? stop({int minFixes = 10}) {
    _sub?.cancel();
    _sub = null;
    if (_fixes.length < minFixes) return null;
    return computeAverage(_fixes);
  }

  void cancel() {
    _sub?.cancel();
    _sub = null;
    _fixes.clear();
    _resetAccumulators();
    if (!_disposed) {
      fixCount.value = 0;
      average.value = null;
      error.value = null;
    }
  }

  void dispose() {
    _disposed = true;
    _sub?.cancel();
    _sub = null;
    fixCount.dispose();
    average.dispose();
    error.dispose();
  }
}

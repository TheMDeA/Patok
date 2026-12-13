import 'dart:math' as math;

import 'package:geolocator/geolocator.dart';
import 'package:maplibre_gl/maplibre_gl.dart';
import 'package:proj4dart/proj4dart.dart' as proj4;

/// Computes UTM grid line coordinates for a visible map region.
class UtmGridGenerator {
  proj4.Projection? _cachedUtm;
  int _cachedZone = -1;
  bool _cachedSouth = false;

  proj4.Projection _utmFor(int zone, bool south) {
    final z = zone.clamp(1, 60);
    final cached = _cachedUtm;
    if (cached != null && _cachedZone == z && _cachedSouth == south) {
      return cached;
    }
    final utm = proj4.Projection.parse(
      '+proj=utm +zone=$z +datum=WGS84 +units=m +no_defs'
      '${south ? ' +south' : ''}',
    );
    _cachedUtm = utm;
    _cachedZone = z;
    _cachedSouth = south;
    return utm;
  }

  /// UTM grid line coordinates ([lon, lat] pairs) for [region].
  /// Line spacing follows the visible width.
  Future<List<List<List<double>>>> lineCoords(LatLngBounds region) async {
    final midLat =
        (region.northeast.latitude + region.southwest.latitude) / 2;
    final widthMeters = Geolocator.distanceBetween(
      midLat,
      region.southwest.longitude,
      midLat,
      region.northeast.longitude,
    );
    final interval = widthMeters < 8000
        ? 500.0
        : widthMeters < 30000
            ? 1000.0
            : widthMeters < 120000
                ? 2000.0
                : widthMeters < 500000
                    ? 5000.0
                    : 10000.0;
    final centerLon =
        (region.northeast.longitude + region.southwest.longitude) / 2;
    final centerLat =
        (region.northeast.latitude + region.southwest.latitude) / 2;
    final zone = (((centerLon + 180) / 6).floor() + 1).clamp(1, 60);
    final utm = _utmFor(zone, centerLat < 0);

    math.Point<double>? toUtm(double lon, double lat) {
      try {
        final p = proj4.Projection.WGS84.transform(
          utm,
          proj4.Point(x: lon, y: lat),
        );
        if (!p.x.isFinite || !p.y.isFinite) return null;
        return math.Point(p.x, p.y);
      } catch (_) {
        return null;
      }
    }

    final sw = toUtm(region.southwest.longitude, region.southwest.latitude);
    final ne = toUtm(region.northeast.longitude, region.northeast.latitude);
    if (sw == null || ne == null) return const [];
    final minE = math.min(sw.x, ne.x), maxE = math.max(sw.x, ne.x);
    final minN = math.min(sw.y, ne.y), maxN = math.max(sw.y, ne.y);

    List<List<double>> gridLine({
      double? easting,
      double? northing,
      double? minE,
      double? maxE,
      double? minN,
      double? maxN,
    }) {
      const samples = 24;
      final pts = <List<double>>[];
      for (var i = 0; i <= samples; i++) {
        double x, y;
        if (easting != null) {
          x = easting;
          y = minN! + (maxN! - minN) * i / samples;
        } else {
          x = minE! + (maxE! - minE) * i / samples;
          y = northing!;
        }
        final p = utm.transform(
          proj4.Projection.WGS84,
          proj4.Point(x: x, y: y),
        );
        if (p.x.isFinite && p.y.isFinite) {
          pts.add([p.x, p.y]);
        }
      }
      return pts;
    }

    const maxLines = 40;
    final lines = <List<List<double>>>[];
    var e = (minE / interval).floor() * interval;
    var count = 0;
    while (e <= maxE && count < maxLines) {
      final line = gridLine(easting: e, minN: minN, maxN: maxN);
      if (line.length >= 2) lines.add(line);
      e += interval;
      count++;
    }
    var n = (minN / interval).floor() * interval;
    count = 0;
    while (n <= maxN && count < maxLines) {
      final line = gridLine(northing: n, minE: minE, maxE: maxE);
      if (line.length >= 2) lines.add(line);
      n += interval;
      count++;
    }
    return lines;
  }
}

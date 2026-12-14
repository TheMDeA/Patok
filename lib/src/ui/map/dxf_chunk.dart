import 'dart:math' as math;

import '../../dxf/dxf_import.dart';

/// Font stack name matching `android/app/src/main/assets/glyphs/NotoSansRegular/`.
const dxfGlyphFontName = 'NotoSansRegular';

/// Returns whether [rune] falls within the bundled offline SDF glyph PBF
/// ranges (`0-255`, `256-511`, `768-1023`, `8192-8447`, `8704-8959`).
bool _isSupportedGlyphRune(int rune) =>
    (rune >= 0x0000 && rune <= 0x01FF) ||
    (rune >= 0x0300 && rune <= 0x03FF) ||
    (rune >= 0x2000 && rune <= 0x20FF) ||
    (rune >= 0x2200 && rune <= 0x22FF);

/// Replaces any code point outside our bundled offline glyph PBF ranges with `?`
/// so MapLibre Native 13.5 never requests an unbundled `.pbf` range and drops
/// the label tile.
String sanitizeDxfLabelText(String text) {
  var allSupported = true;
  for (final r in text.runes) {
    if (!_isSupportedGlyphRune(r)) {
      allSupported = false;
      break;
    }
  }
  if (allSupported) return text;
  final buf = StringBuffer();
  for (final r in text.runes) {
    if (_isSupportedGlyphRune(r)) {
      buf.writeCharCode(r);
    } else {
      buf.write('?');
    }
  }
  return buf.toString();
}

/// Result of planning how the map camera should frame a DXF drawing's bounds.
sealed class DxfZoomPlan {
  const DxfZoomPlan();
}

/// The bounds cannot be framed on a WGS84 Web Mercator map.
class DxfZoomInvalid extends DxfZoomPlan {
  const DxfZoomInvalid(this.reason);
  final String reason;
}

/// Collapsed or point extent — zoom to the center point directly.
class DxfZoomPoint extends DxfZoomPlan {
  const DxfZoomPoint(this.lon, this.lat, this.zoom);
  final double lon;
  final double lat;
  final double zoom;
}

/// Non-degenerate bounding box to frame with `newLatLngBounds`.
class DxfZoomBounds extends DxfZoomPlan {
  const DxfZoomBounds(this.minLon, this.minLat, this.maxLon, this.maxLat);
  final double minLon;
  final double minLat;
  final double maxLon;
  final double maxLat;
}

/// Validates and normalizes WGS84 [bounds] (`[minLon, minLat, maxLon, maxLat]`)
/// for camera animation, handling out-of-range coordinates, single-point
/// drawings, and 1D horizontal/vertical lines safely.
DxfZoomPlan planDxfZoom(List<double> bounds) {
  if (bounds.length != 4 || bounds.any((v) => !v.isFinite)) {
    return const DxfZoomInvalid('the drawing has no usable extent.');
  }
  final minLon = bounds[0];
  final minLat = bounds[1];
  final maxLon = bounds[2];
  final maxLat = bounds[3];
  if (minLon > maxLon || minLat > maxLat) {
    return const DxfZoomInvalid('the drawing has no usable extent.');
  }
  if (minLon < -180 || maxLon > 180 || minLat < -90 || maxLat > 90) {
    return const DxfZoomInvalid(
      'coordinates fall outside valid world bounds '
      '(check the selected UTM zone or local grid).',
    );
  }
  final dLon = maxLon - minLon;
  final dLat = maxLat - minLat;
  if (dLon < 1e-6 && dLat < 1e-6) {
    return DxfZoomPoint(
      ((minLon + maxLon) / 2).clamp(-180.0, 180.0),
      ((minLat + maxLat) / 2).clamp(-85.0, 85.0),
      17.0,
    );
  }
  var zMinLon = minLon;
  var zMaxLon = maxLon;
  var zMinLat = minLat.clamp(-85.0, 85.0);
  var zMaxLat = maxLat.clamp(-85.0, 85.0);
  final lonSpan = zMaxLon - zMinLon;
  final latSpan = zMaxLat - zMinLat;
  if (lonSpan < 1e-7 && latSpan < 1e-7) {
    return DxfZoomPoint(
      ((zMinLon + zMaxLon) / 2).clamp(-180.0, 180.0),
      ((zMinLat + zMaxLat) / 2).clamp(-85.0, 85.0),
      17.0,
    );
  }
  if (lonSpan < 1e-7) {
    final pad = math.max(latSpan * 0.1, 1e-5);
    zMinLon = (zMinLon - pad).clamp(-180.0, 180.0);
    zMaxLon = (zMaxLon + pad).clamp(-180.0, 180.0);
  }
  if (latSpan < 1e-7) {
    final pad = math.max(lonSpan * 0.1, 1e-5);
    zMinLat = (zMinLat - pad).clamp(-85.0, 85.0);
    zMaxLat = (zMaxLat + pad).clamp(-85.0, 85.0);
  }
  return DxfZoomBounds(zMinLon, zMinLat, zMaxLon, zMaxLat);
}

/// Live state for one DXF import's map overlay.
class DxfOverlayState {
  DxfOverlayState(this.imp);

  /// The library entry (replaced if the model object is reloaded).
  DxfImport imp;

  /// Size-bounded feature chunks: each chunk uses separate GeoJSON sources
  /// for vector geometry and text labels so glyph loading can never block
  /// linework, fills, or points.
  List<DxfChunk> chunks = [];

  /// MapLibre layer and source ids created for this import (for cleanup).
  final List<String> layerIds = [];
  final List<String> sourceIds = [];

  /// Per-kind layer ids for fast opacity updates.
  final List<String> fillLayerIds = [];
  final List<String> lineLayerIds = [];
  final List<String> pointLayerIds = [];
  final List<String> labelLayerIds = [];

  /// Chunk indices whose isolated label GeoJSON source was added.
  final Set<int> labelSourceChunks = {};

  /// Opacity actually applied to the native layers, and the CAD-layer
  /// fingerprint the chunk sources were built from.
  double appliedOpacity = 1.0;
  int appliedCadFingerprint = 0;
}

/// One size-bounded slice of an import's features, with vector geometry
/// cleanly separated from text labels.
class DxfChunk {
  DxfChunk(
    this.geometryByCadLayer,
    this.labelsByCadLayer,
    this.hasFills,
    this.hasLines,
    this.hasPoints,
    this.labelLayers,
  );

  /// CAD layer -> geometry (`fill`, `line`, `point`) features in this chunk.
  final Map<String, List<Map<String, dynamic>>> geometryByCadLayer;

  /// CAD layer -> sanitized `label` features in this chunk.
  final Map<String, List<Map<String, dynamic>>> labelsByCadLayer;

  final bool hasFills;
  final bool hasLines;
  final bool hasPoints;

  /// Label layers to create: one per text-height bucket that exists.
  /// Empty when the chunk has no labels.
  final List<DxfLabelLayer> labelLayers;

  bool get hasGeometry => hasFills || hasLines || hasPoints;
  bool get hasLabels => labelLayers.isNotEmpty;

  /// GeoJSON FeatureCollection containing only geometry (`fill`, `line`,
  /// `point`) features enabled in [cadLayers].
  Map<String, dynamic> geometryGeoJson(Map<String, bool> cadLayers) =>
      _featureCollection(geometryByCadLayer, cadLayers);

  /// GeoJSON FeatureCollection containing only `label` features enabled in
  /// [cadLayers].
  Map<String, dynamic> labelGeoJson(Map<String, bool> cadLayers) =>
      _featureCollection(labelsByCadLayer, cadLayers);

  static Map<String, dynamic> _featureCollection(
    Map<String, List<Map<String, dynamic>>> byLayer,
    Map<String, bool> cadLayers,
  ) =>
      {
        'type': 'FeatureCollection',
        'features': [
          for (final entry in byLayer.entries)
            if (cadLayers[entry.key] ?? true) ...entry.value,
        ],
      };

  /// Partitions [byCadLayer] into separate geometry and label maps and
  /// computes layer presence flags plus label-height buckets.
  static DxfChunk analyze(
    Map<String, List<Map<String, dynamic>>> byCadLayer,
  ) {
    final geometryByCadLayer = <String, List<Map<String, dynamic>>>{};
    final labelsByCadLayer = <String, List<Map<String, dynamic>>>{};
    final heights = <double>[];
    var hasFills = false;
    var hasLines = false;
    var hasPoints = false;
    var hasLabels = false;

    for (final entry in byCadLayer.entries) {
      final layer = entry.key;
      for (final f in entry.value) {
        final props = f['properties'] as Map?;
        final kind = props?['kind'] as String?;
        if (kind == null) continue;
        if (kind == 'label') {
          final rawText = props!['text'];
          if (rawText is! String || rawText.isEmpty) continue;
          final safeText = sanitizeDxfLabelText(rawText);
          final outFeature = safeText == rawText
              ? f
              : <String, dynamic>{
                  ...f,
                  'properties': <String, dynamic>{
                    ...props.cast<String, dynamic>(),
                    'text': safeText,
                  },
                };
          (labelsByCadLayer[layer] ??= []).add(outFeature);
          hasLabels = true;
          final h = (props['height'] as num?)?.toDouble();
          if (h != null && h.isFinite && h > 0) heights.add(h);
        } else if (kind == 'fill' || kind == 'line' || kind == 'point') {
          (geometryByCadLayer[layer] ??= []).add(f);
          if (kind == 'fill') {
            hasFills = true;
          } else if (kind == 'line') {
            hasLines = true;
          } else {
            hasPoints = true;
          }
        }
      }
    }

    final labelLayers = <DxfLabelLayer>[];
    if (hasLabels) {
      if (heights.isEmpty) {
        labelLayers.add(
          const DxfLabelLayer('', 12.0, [
            'all',
            ['==', ['get', 'kind'], 'label'],
          ]),
        );
      } else {
        heights.sort();
        final med = heights[heights.length ~/ 2];
        final low = med * 0.7, high = med * 1.4;
        if (heights.any((h) => h < low)) {
          labelLayers.add(
            DxfLabelLayer('_s', 10.0, [
              'all',
              ['==', ['get', 'kind'], 'label'],
              ['has', 'height'],
              ['<', ['get', 'height'], low],
            ]),
          );
        }
        labelLayers.add(
          DxfLabelLayer('', 12.0, [
            'all',
            ['==', ['get', 'kind'], 'label'],
            [
              'any',
              ['!', ['has', 'height']],
              [
                'all',
                ['>=', ['get', 'height'], low],
                ['<=', ['get', 'height'], high],
              ],
            ],
          ]),
        );
        if (heights.any((h) => h > high)) {
          labelLayers.add(
            DxfLabelLayer('_l', 18.0, [
              'all',
              ['==', ['get', 'kind'], 'label'],
              ['has', 'height'],
              ['>', ['get', 'height'], high],
            ]),
          );
        }
      }
    }
    return DxfChunk(
      geometryByCadLayer,
      labelsByCadLayer,
      hasFills,
      hasLines,
      hasPoints,
      labelLayers,
    );
  }
}

/// One symbol layer for a text-height bucket of DXF labels.
class DxfLabelLayer {
  const DxfLabelLayer(this.suffix, this.size, this.filter);

  /// Layer-id suffix ('' = medium/default, '_s', '_l').
  final String suffix;

  /// Text size in points.
  final double size;

  /// MapLibre filter selecting this bucket's labels.
  final List<dynamic> filter;
}

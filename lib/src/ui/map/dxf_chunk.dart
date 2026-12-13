import '../../dxf/dxf_import.dart';

/// Live state for one DXF import's map overlay.
class DxfOverlayState {
  DxfOverlayState(this.imp);

  /// The library entry (replaced if the model object is reloaded).
  DxfImport imp;

  /// Size-bounded feature chunks: one GeoJSON source per chunk so large
  /// drawings stay under the ~1 MB Android method-channel limit.
  List<DxfChunk> chunks = [];

  /// MapLibre layer ids created for this import (for removal).
  final List<String> layerIds = [];

  /// Opacity actually applied to the native layers, and the CAD-layer
  /// fingerprint the chunk sources were built from.
  double appliedOpacity = 1.0;
  int appliedCadFingerprint = 0;
}

/// One size-bounded slice of an import's features.
class DxfChunk {
  DxfChunk(
    this.byCadLayer,
    this.fillColors,
    this.lineColors,
    this.pointColors,
    this.labelLayers,
  );

  /// CAD layer -> features in this chunk (all layers, unfiltered).
  final Map<String, List<Map<String, dynamic>>> byCadLayer;

  /// Distinct colors present per kind — only layers for these are created.
  final List<String> fillColors;
  final List<String> lineColors;
  final List<String> pointColors;

  /// Label layers to create: one per text-height bucket that exists.
  /// Empty when the chunk has no labels.
  final List<DxfLabelLayer> labelLayers;

  /// Derives per-kind colors and label-height buckets from [byCadLayer].
  static DxfChunk analyze(
    Map<String, List<Map<String, dynamic>>> byCadLayer,
  ) {
    final kindColors = <String, Set<String>>{};
    final heights = <double>[];
    var hasLabels = false;
    for (final feats in byCadLayer.values) {
      for (final f in feats) {
        final props = f['properties'] as Map;
        final kind = props['kind'] as String?;
        if (kind == null) continue;
        if (kind == 'label') {
          hasLabels = true;
          final h = (props['height'] as num?)?.toDouble();
          if (h != null && h.isFinite && h > 0) heights.add(h);
        } else {
          (kindColors[kind] ??= {}).add(props['color'] as String);
        }
      }
    }
    List<String> sorted(String kind) =>
        (kindColors[kind] ?? <String>{}).toList()..sort();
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
              ['>', ['get', 'height'], high],
            ]),
          );
        }
      }
    }
    return DxfChunk(
      byCadLayer,
      sorted('fill'),
      sorted('line'),
      sorted('point'),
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

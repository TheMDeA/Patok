import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:patok/src/ui/map/dxf_chunk.dart';

Map<String, dynamic> _geomFeature(String kind, String color) => {
      'type': 'Feature',
      'geometry': kind == 'fill'
          ? {
              'type': 'Polygon',
              'coordinates': [
                [
                  [115.0, -2.0],
                  [115.1, -2.0],
                  [115.1, -2.1],
                  [115.0, -2.0],
                ],
              ],
            }
          : kind == 'line'
              ? {
                  'type': 'LineString',
                  'coordinates': [
                    [115.0, -2.0],
                    [115.1, -2.1],
                  ],
                }
              : {
                  'type': 'Point',
                  'coordinates': [115.0, -2.0],
                },
      'properties': {'kind': kind, 'color': color},
    };

Map<String, dynamic> _labelFeature(String text, {double? height}) => {
      'type': 'Feature',
      'geometry': {
        'type': 'Point',
        'coordinates': [115.05, -2.05],
      },
      'properties': {
        'kind': 'label',
        'color': '#00FF00',
        'text': text,
        'height': ?height,
      },
    };

void main() {
  group('DxfChunk.analyze', () {
    test('separates geometry and label sources and honors CAD layer toggles',
        () {
      final chunk = DxfChunk.analyze({
        'PIT': [
          _geomFeature('fill', '#FF0000'),
          _geomFeature('line', '#00FF00'),
          _geomFeature('point', '#0000FF'),
          _labelFeature('Bench 120', height: 2.5),
        ],
        'HAUL': [
          _geomFeature('line', '#FFFF00'),
          _labelFeature('Ramp A', height: 5.0),
        ],
      });

      expect(chunk.hasFills, isTrue);
      expect(chunk.hasLines, isTrue);
      expect(chunk.hasPoints, isTrue);
      expect(chunk.hasGeometry, isTrue);
      expect(chunk.hasLabels, isTrue);

      final allGeom = chunk.geometryGeoJson({'PIT': true, 'HAUL': true});
      final allGeomFeats = allGeom['features'] as List;
      expect(allGeomFeats, hasLength(4));
      for (final f in allGeomFeats) {
        final props = (f as Map)['properties'] as Map;
        expect(props['kind'], isNot('label'));
      }

      final allLbl = chunk.labelGeoJson({'PIT': true, 'HAUL': true});
      final allLblFeats = allLbl['features'] as List;
      expect(allLblFeats, hasLength(2));
      for (final f in allLblFeats) {
        final props = (f as Map)['properties'] as Map;
        expect(props['kind'], 'label');
      }

      final onlyPitGeom =
          chunk.geometryGeoJson({'PIT': true, 'HAUL': false})['features']
              as List;
      expect(onlyPitGeom, hasLength(3));
      final onlyHaulLbl =
          chunk.labelGeoJson({'PIT': false, 'HAUL': true})['features'] as List;
      expect(onlyHaulLbl, hasLength(1));
      expect((onlyHaulLbl.single as Map)['properties']['text'], 'Ramp A');
    });

    test('labels-only chunk has hasGeometry == false and hasLabels == true', () {
      final chunk = DxfChunk.analyze({
        'TEXT': [_labelFeature('RL +100')],
      });
      expect(chunk.hasGeometry, isFalse);
      expect(chunk.hasFills, isFalse);
      expect(chunk.hasLines, isFalse);
      expect(chunk.hasPoints, isFalse);
      expect(chunk.hasLabels, isTrue);
      expect(chunk.geometryGeoJson({'TEXT': true})['features'], isEmpty);
      expect(chunk.labelGeoJson({'TEXT': true})['features'], hasLength(1));
    });

    test('skips empty labels and sanitizes unsupported glyphs', () {
      final chunk = DxfChunk.analyze({
        'TEXT': [
          _labelFeature(''),
          _labelFeature('Elev 90° ±5m 日本'),
        ],
      });
      expect(chunk.hasLabels, isTrue);
      final feats = chunk.labelGeoJson({'TEXT': true})['features'] as List;
      expect(feats, hasLength(1));
      expect((feats.single as Map)['properties']['text'], 'Elev 90° ±5m ??');
    });

    test('small and large height-bucket filters guard with has height', () {
      final chunk = DxfChunk.analyze({
        'TEXT': [
          _labelFeature('s', height: 1.0),
          _labelFeature('m1', height: 5.0),
          _labelFeature('m2', height: 5.0),
          _labelFeature('l', height: 20.0),
        ],
      });
      final bySuffix = {for (final l in chunk.labelLayers) l.suffix: l};
      expect(bySuffix.keys, containsAll(['_s', '', '_l']));
      expect(
        jsonEncode(bySuffix['_s']!.filter),
        contains('["has","height"]'),
      );
      expect(
        jsonEncode(bySuffix['_l']!.filter),
        contains('["has","height"]'),
      );
    });
  });

  group('sanitizeDxfLabelText', () {
    test('preserves ASCII, Latin-1 symbols, Greek, punctuation, and math', () {
      const sample = 'RL +125.5m °C ±0.2 m² m³ Ø150 µm ΔN Ω – — • ≤ ≥ ≈';
      expect(sanitizeDxfLabelText(sample), sample);
    });

    test('replaces replacement char, CJK, and emoji with ?', () {
      expect(sanitizeDxfLabelText('Bad\uFFFDText 掘削 🚧'), 'Bad?Text ?? ?');
    });
  });

  group('planDxfZoom', () {
    test('rejects non-finite, malformed, and inverted bounds', () {
      expect(planDxfZoom([]), isA<DxfZoomInvalid>());
      expect(planDxfZoom([double.nan, 0, 1, 1]), isA<DxfZoomInvalid>());
      expect(planDxfZoom([10, 0, 5, 1]), isA<DxfZoomInvalid>());
      expect(planDxfZoom([0, 10, 1, 5]), isA<DxfZoomInvalid>());
    });

    test('rejects coordinates outside WGS84 world bounds', () {
      expect(planDxfZoom([115.0, -2.0, 181.0, -1.9]), isA<DxfZoomInvalid>());
      expect(planDxfZoom([115.0, -91.0, 115.1, -1.9]), isA<DxfZoomInvalid>());
    });

    test('returns DxfZoomPoint for single point or tiny extent', () {
      final plan = planDxfZoom([115.1234, -2.5678, 115.1234, -2.5678]);
      expect(plan, isA<DxfZoomPoint>());
      final pt = plan as DxfZoomPoint;
      expect(pt.lon, closeTo(115.1234, 1e-9));
      expect(pt.lat, closeTo(-2.5678, 1e-9));
      expect(pt.zoom, 17.0);
    });

    test('pads collapsed axis for 1D horizontal or vertical lines', () {
      final horiz = planDxfZoom([115.0, -2.0, 115.01, -2.0]) as DxfZoomBounds;
      expect(horiz.maxLon - horiz.minLon, closeTo(0.01, 1e-9));
      expect(horiz.maxLat, greaterThan(horiz.minLat));

      final vert = planDxfZoom([115.0, -2.0, 115.0, -1.99]) as DxfZoomBounds;
      expect(vert.maxLat - vert.minLat, closeTo(0.01, 1e-9));
      expect(vert.maxLon, greaterThan(vert.minLon));
    });

    test('clamps extreme polar latitudes to Web Mercator limits', () {
      final polar = planDxfZoom([10.0, -89.5, 12.0, 89.5]) as DxfZoomBounds;
      expect(polar.minLat, -85.0);
      expect(polar.maxLat, 85.0);
    });
  });

  group('offline glyph style assets', () {
    test('map_style.json specifies local asset:// glyphs template', () {
      final raw = File('assets/map_style.json').readAsStringSync();
      final decoded = jsonDecode(raw) as Map<String, dynamic>;
      expect(decoded['glyphs'], 'asset://glyphs/{fontstack}/{range}.pbf');
    });

    test('bundled Android glyph PBF files exist and are non-empty', () {
      const ranges = [
        '0-255.pbf',
        '256-511.pbf',
        '768-1023.pbf',
        '8192-8447.pbf',
        '8704-8959.pbf',
      ];
      for (final r in ranges) {
        final f =
            File('android/app/src/main/assets/glyphs/$dxfGlyphFontName/$r');
        expect(f.existsSync(), isTrue, reason: 'Missing $r');
        expect(f.lengthSync(), greaterThan(1000), reason: 'Too small: $r');
      }
    });
  });
}

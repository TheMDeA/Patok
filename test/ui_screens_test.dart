import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:geolocator/geolocator.dart';
import 'package:material_ui/material_ui.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:patok/src/dxf/dxf_crs.dart';
import 'package:patok/src/formatters.dart';
import 'package:patok/src/models.dart';
import 'package:patok/src/services.dart';
import 'package:patok/src/ui/app_scope.dart';
import 'package:patok/src/ui/field_screen.dart';
import 'package:patok/src/ui/map_info_sheet.dart';
import 'package:patok/src/ui/settings_screen.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakeLocation extends LocationService {
  _FakeLocation(this.stream);
  final StreamController<Position> stream;

  @override
  Future<bool> ensurePermission() async => true;

  @override
  Stream<Position> positionStream() => stream.stream;

  @override
  Stream<Position> rawPositionStream() => stream.stream;

  @override
  void startPositionUpdates() {}

  @override
  void stopPositionUpdates() {}
}

Position _fix(double lon, double lat) => Position(
      longitude: lon,
      latitude: lat,
      timestamp: DateTime.now(),
      accuracy: 3,
      altitude: 0,
      altitudeAccuracy: 0,
      heading: 0,
      headingAccuracy: 0,
      speed: 0,
      speedAccuracy: 0,
    );

void main() {
  late Directory docsDir;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    docsDir = await Directory.systemTemp.createTemp('patok-ui-');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      (MethodCall call) async {
        if (call.method == 'getApplicationDocumentsDirectory') {
          return docsDir.path;
        }
        return null;
      },
    );
  });

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    PackageInfo.setMockInitialValues(
      appName: 'Patok',
      packageName: 'com.dmda.patok',
      version: '1.0.4',
      buildNumber: '5',
      buildSignature: '',
    );
  });

  tearDown(() async {
    final patokDir = Directory('${docsDir.path}/patok');
    if (await patokDir.exists()) {
      await patokDir.delete(recursive: true);
    }
  });

  tearDownAll(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      null,
    );
    await docsDir.delete(recursive: true);
  });

  Future<
      ({
        AppScope scope,
        TrackRecorder recorder,
        SettingsService settings,
        StreamController<Position> gps
      })> buildTestApp(WidgetTester tester, Widget child) async {
    final gps = StreamController<Position>.broadcast();
    final location = _FakeLocation(gps);
    late final MapLibrary library;
    late final RenderService render;
    late final ImportService importService;
    late final ThumbnailService thumbs;
    late final GnssService gnss;
    late final TrackRecorder recorder;
    late final SettingsService settings;
    late final FieldDataStore fieldData;
    late final DxfLocalGridStore localGrids;

    await tester.runAsync(() async {
      render = RenderService();
      library = await MapLibrary.load();
      importService = ImportService(library, render);
      thumbs = ThumbnailService(render);
      gnss = GnssService();
      recorder = TrackRecorder(location);
      settings = await SettingsService.load();
      fieldData = await FieldDataStore.load();
      localGrids = await DxfLocalGridStore.load(
        Directory('${docsDir.path}/patok'),
      );
    });

    addTearDown(() async {
      recorder.dispose();
      gnss.dispose();
      settings.dispose();
      fieldData.dispose();
      await gps.close();
    });

    final scope = AppScope(
      library: library,
      renderService: render,
      importService: importService,
      thumbnailService: thumbs,
      locationService: location,
      gnssService: gnss,
      trackRecorder: recorder,
      settings: settings,
      fieldData: fieldData,
      localGrids: localGrids,
      child: MaterialApp(home: child),
    );
    await tester.pumpWidget(scope);
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    return (
      scope: scope,
      recorder: recorder,
      settings: settings,
      gps: gps,
    );
  }

  group('formatters & field export', () {
    test('formats bytes, lengths, areas, coords, and DXF CRS', () {
      expect(formatBytes(500), '500 B');
      expect(formatBytes(2048), '2.0 KB');
      expect(formatBytes(3 * 1024 * 1024), '3.0 MB');

      expect(formatLength(42.34), '42.3 m');
      expect(formatLength(1250), '1.25 km');

      expect(formatArea(850), '850 m²');
      expect(formatArea(25000), '2.50 ha');

      expect(formatCoords(117.0, -7.23, 'latlon'), '-7.23000, 117.00000');
      expect(formatCoords(117.0, -7.23, 'utm'), startsWith('50S '));

      expect(
        formatDxfCrs(DxfUtm(zone: 50, southernHemisphere: true)),
        'UTM 50S',
      );
      expect(
        formatDxfCrs(DxfUtm(zone: 12, southernHemisphere: false)),
        'UTM 12N',
      );
      final grid = DxfLocalGrid(
        name: 'Pit Grid',
        zone: 50,
        southernHemisphere: true,
        e1: 0,
        n1: 0,
        lon1: 117.0,
        lat1: -2.0,
        e2: 100,
        n2: 0,
        lon2: 117.001,
        lat2: -2.0,
      );
      expect(formatDxfCrs(grid), 'Pit Grid');
    });

    test('exportFieldDataAsGpx escapes XML and closes polygons', () {
      final wps = [
        Waypoint(
          id: 'w1',
          name: 'WP & <1> "A\'',
          longitude: 106.8,
          latitude: -6.2,
          note: 'B < C & D',
          createdAt: DateTime.utc(2026, 4, 5, 1, 2, 3),
        ),
      ];
      final ms = [
        Measurement(
          id: 'm1',
          name: 'Pit <A>',
          points: const [
            [106.8, -6.2],
            [106.81, -6.2],
            [106.81, -6.21],
          ],
          lengthMeters: 1500,
          areaSqMeters: 25000,
        ),
      ];

      final gpx = exportFieldDataAsGpx(wps, ms);
      expect(gpx, contains('<?xml version="1.0" encoding="UTF-8"?>'));
      expect(gpx, contains('<wpt lat="-6.2" lon="106.8">'));
      expect(gpx, contains('WP &amp; &lt;1&gt; &quot;A&apos;'));
      expect(gpx, contains('B &lt; C &amp; D'));
      expect(gpx, contains('<name>Pit &lt;A&gt;</name>'));
      // 3 vertices closed to 4 track points for area measurements.
      expect('<trkpt '.allMatches(gpx).length, 4);
    });

    test('exportFieldDataAsGeoJson outputs Point, LineString, and closed Polygon',
        () {
      final wps = [
        Waypoint(
          id: 'w1',
          name: 'Peg 1',
          longitude: 106.8,
          latitude: -6.2,
        ),
      ];
      final ms = [
        Measurement(
          id: 'm1',
          name: 'Line',
          points: const [
            [106.8, -6.2],
            [106.81, -6.2],
          ],
          lengthMeters: 1100,
        ),
        Measurement(
          id: 'm2',
          name: 'Poly',
          points: const [
            [106.8, -6.2],
            [106.81, -6.2],
            [106.81, -6.21],
          ],
          lengthMeters: 3000,
          areaSqMeters: 50000,
        ),
      ];

      final decoded =
          jsonDecode(exportFieldDataAsGeoJson(wps, ms)) as Map<String, dynamic>;
      expect(decoded['type'], 'FeatureCollection');
      final features = decoded['features'] as List;
      expect(features, hasLength(3));
      expect(features[0]['geometry']['type'], 'Point');
      expect(features[1]['geometry']['type'], 'LineString');
      expect(features[2]['geometry']['type'], 'Polygon');
      final ring = features[2]['geometry']['coordinates'][0] as List;
      expect(ring, hasLength(4));
      expect(ring.first, ring.last);
    });
  });

  group('widget screens', () {
    testWidgets('SettingsScreen renders info and toggles sunlight mode',
        (tester) async {
      final ctx = await buildTestApp(tester, const SettingsScreen());
      await tester.pumpAndSettle();

      expect(find.text('Settings'), findsOneWidget);
      expect(find.text('Sunlight mode'), findsOneWidget);
      expect(find.text('Coordinate format'), findsOneWidget);

      await tester.tap(find.text('Sunlight mode'));
      await tester.pumpAndSettle();
      expect(ctx.settings.sunlightMode, isTrue);

      await tester.scrollUntilVisible(find.text('Patok 1.0.4'), 200);
      expect(find.text('Patok 1.0.4'), findsOneWidget);
    });

    testWidgets('showMapInfoSheet zero-pads date and guards empty bounds',
        (tester) async {
      final map = GeoMap(
        id: 'map-1',
        name: 'Empty bounds map',
        fileName: 'map.pdf',
        addedAt: DateTime(2025, 3, 5),
        pages: [
          GeoMapPage(
            pageIndex: 0,
            name: 'Page 1',
            georef: PageGeoref(
              pageIndex: 0,
              pageWidthPt: 720,
              pageHeightPt: 360,
              rotation: 0,
              kind: GeorefKind.ogc,
              a: 1,
              b: 0,
              c: 0,
              d: 0,
              e: 1,
              f: 0,
              srcIsLonLat: true,
            ),
            cornerLonLat: const [],
          ),
        ],
      );

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => FilledButton(
                onPressed: () => showMapInfoSheet(context, map),
                child: const Text('Info'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Info'));
      await tester.pumpAndSettle();

      expect(find.text('05/03/2025'), findsOneWidget);
      expect(find.text('—'), findsOneWidget);
    });

    testWidgets('FieldScreen displays partial track recovery card and export menu',
        (tester) async {
      final ctx = await buildTestApp(
        tester,
        FieldScreen(
          onGoToGps: () {},
          onMeasure: () {},
        ),
      );
      for (var i = 0; i < 40; i++) {
        await tester.pump();
        if (find.byType(CircularProgressIndicator).evaluate().isEmpty) break;
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)),
        );
      }
      await tester.pumpAndSettle();

      // Simulate an interrupted recording with 2 collected fixes.
      await tester.runAsync(() async {
        await ctx.recorder.start();
        ctx.gps.add(_fix(106.8, -6.2));
        ctx.gps.add(_fix(106.801, -6.201));
        await Future<void>.delayed(const Duration(milliseconds: 20));
        ctx.gps.addError(StateError('revoked'));
        await Future<void>.delayed(const Duration(milliseconds: 30));
      });
      await tester.pumpAndSettle();

      expect(find.text('Unsaved track (2 pts)'), findsOneWidget);
      expect(find.widgetWithText(TextButton, 'Discard'), findsOneWidget);
      expect(find.widgetWithText(FilledButton, 'Save'), findsOneWidget);

      await tester.tap(find.widgetWithText(TextButton, 'Discard'));
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
      await tester.pumpAndSettle();

      expect(find.text('Unsaved track (2 pts)'), findsNothing);
      expect(ctx.recorder.hasUnsavedTrack.value, isFalse);

      await tester.tap(find.byTooltip('Export field data'));
      await tester.pumpAndSettle();
      expect(find.text('Export GPX (copy)'), findsOneWidget);
      expect(find.text('Export GeoJSON (copy)'), findsOneWidget);
    });
  });
}

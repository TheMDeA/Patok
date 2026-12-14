import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:geolocator/geolocator.dart';
import 'package:maplibre_gl/maplibre_gl.dart';
import 'package:material_ui/material_ui.dart';
import 'package:uuid/uuid.dart';

import '../dxf/dxf_import.dart';
import '../formatters.dart';
import '../geopdf/georef.dart';
import '../models.dart';
import '../refresh_guard.dart';
import '../services.dart';
import '../theme.dart';
import 'app_scope.dart';
import 'map/dxf_chunk.dart';
import 'map/layers_sheet.dart';
import 'map/map_widgets.dart';
import 'map/utm_grid.dart';
import 'map/waypoint_sheet.dart';

const _uuid = Uuid();

/// Map workspace: full-bleed MapLibre map with imported georeferenced
/// PDF pages as image overlays, DXF CAD vector overlays, GPS, layers sheet,
/// measure mode and a coordinate readout bar.
///
/// Lives inside [HomeScreen]'s tab stack; cross-tab actions (open map,
/// open DXF, jump to point, start measure, go to GPS) go through the public
/// methods below.
class MapScreen extends StatefulWidget {
  const MapScreen({super.key, this.onBrowseMaps, this.onOpenField});

  /// Called when the user taps the empty-state button (no maps yet).
  final VoidCallback? onBrowseMaps;

  /// Called when the user taps the recording pill (jump to Field tab).
  final VoidCallback? onOpenField;

  @override
  State<MapScreen> createState() => MapScreenState();
}

class MapScreenState extends State<MapScreen> {
  MapLibreMapController? _controller;
  String? _styleJson;
  bool _busy = false;
  String? _status;
  bool _hasLocationPermission = false;

  final Set<String> _sourceIds = {};
  final Set<String> _layerIds = {};

  // Dirty-checking for tab switches: re-render only when the library
  // or the render DPI changed while the Map tab was hidden. Tracked
  // separately for maps and DXF so a DXF-only change doesn't pay for a
  // full PDF re-render (and vice versa).
  int _lastMapFingerprint = 0;
  int _lastDxfFingerprint = 0;
  double _lastDpi = -1;

  // High-detail overlay: hi-res re-render of the visible region when
  // zoomed in (keeps PDF text sharp like a native viewer).
  static const _detailSrcPrefix = 'patok_src_detail_';
  static const _detailLyrPrefix = 'patok_lyr_detail_';
  final Set<String> _detailLayerIds = {};
  final Set<String> _detailSourceIds = {};
  int _detailGen = 0; // cancels stale in-flight detail renders
  Timer? _detailDebounce; // settle-debounce for detail renders
  bool _precisionMode = false;
  bool _followMe = false; // crosshair placement mode
  bool _compassNudgeShown = false; // figure-8 nudge, once per session
  bool _showCompassNudge = false;
  String _detailKey = ''; // page + quantized viewport + zoom bucket
  // Base overlay bitmap width (px) and page top-edge width (meters),
  // per page key: used to decide when the base is being upscaled.
  final Map<String, int> _basePxWidth = {};
  final Map<String, double> _baseMetersWidth = {};

  String _pageKey(GeoMap m, GeoMapPage p) => '${m.id}_${p.pageIndex}';

  // Measure mode.
  bool _measureMode = false;
  final List<LatLng> _measurePoints = [];

  // Coordinate readout. Notifiers, not plain fields: the GPS bar
  // listens to them directly, so a GPS fix no longer rebuilds the
  // whole screen (see GpsBar).
  final ValueNotifier<String> _coordText = ValueNotifier('—');
  StreamSubscription<Position>? _posSub;
  final ValueNotifier<Position?> _lastGps = ValueNotifier(null);

  /// Whether the Map tab is currently visible. The screen is never
  /// disposed (IndexedStack), so the GPS bar / REC pill timers gate on
  /// this instead of ticking while the app opens on another tab.
  final ValueNotifier<bool> _tabVisible = ValueNotifier(false);

  /// Meters per screen pixel at the current camera; drives the scale bar.
  final ValueNotifier<double> _metersPerPx = ValueNotifier(0);

  late final TrackRecorder _trackRecorder;
  late final GnssService _gnssService;
  late final MapLibrary _library;
  final UtmGridGenerator _utmGrid = UtmGridGenerator();

  AppScope get _scope => AppScope.of(context);

  @override
  void initState() {
    super.initState();
    _loadStyle();
    _library = _scope.library..addListener(_onLibraryChanged);
    _trackRecorder = _scope.trackRecorder;
    _gnssService = _scope.gnssService;
    _loadFieldData(); // warm the in-memory cache
    _trackRecorder.livePoints.addListener(_onTrackUpdate);
  }

  void _onLibraryChanged() {
    if (mounted) setState(() {});
  }

  void _onTrackUpdate() {
    _redrawTrack();
  }

  @override
  void dispose() {
    _library.removeListener(_onLibraryChanged);
    _trackRecorder.livePoints.removeListener(_onTrackUpdate);
    _posSub?.cancel();
    _metersPerPx.dispose();
    _coordText.dispose();
    _lastGps.dispose();
    _tabVisible.dispose();
    _trackRedrawTimer?.cancel();
    _detailDebounce?.cancel();
    // Never leave a pick caller hanging.
    _pickCompleter?.complete(null);
    _pickCompleter = null;
    super.dispose();
  }

  Future<void> _loadStyle() async {
    final s = await rootBundle.loadString('assets/map_style.json');
    if (mounted) setState(() => _styleJson = s);
  }

  Future<void> _startGps() async {
    if (_posSub != null) return; // Already subscribed (e.g. tab re-shown).
    final ok = await _scope.locationService.ensurePermission();
    if (!ok) return;
    if (!_hasLocationPermission && mounted) {
      setState(() => _hasLocationPermission = true);
    }
    _posSub = _scope.locationService.positionStream().listen(
      (p) {
        _lastGps.value = p;
        _updateCoordReadout();
        _maybeShowCompassNudge(p);
      },
      onError: (Object e) {
        debugPrint('Patok: GPS stream error: $e');
      },
    );
  }

  // ------------------------------------------------------------ overlays

  String _sourceId(GeoMap m, GeoMapPage p) => 'fa_src_${m.id}_${p.pageIndex}';
  String _layerId(GeoMap m, GeoMapPage p) => 'fa_lyr_${m.id}_${p.pageIndex}';

  Future<void> _onStyleLoaded() => _styleGuard.run(_onStyleLoadedInner);

  Future<void> _onStyleLoadedInner() async {
    // A style reload wipes all custom layers/sources: clear DXF tracking
    // while _styleReady is false, rebuild the annotation stack first so
    // PDF & DXF overlays can reference it, then refresh both overlays.
    _styleReady = false;
    _annLayersReady = false;
    await _dxfGuard.run(() async {
      _dxfOverlays.clear();
    });
    await _ensureAnnotationLayers();
    if (!_annLayersReady) return;
    _styleReady = true;
    await _refreshOverlays();
    await _refreshDxfOverlays();
    await _loadFieldData();
    await _redrawAnnotations();
  }

  /// Serializes overlay and DXF mutations so rapid layer toggles/opacity changes
  /// execute in FIFO order rather than racing or dropping distinct mutations.
  final SerialQueue _overlaysGuard = SerialQueue();
  final SerialQueue _dxfGuard = SerialQueue();
  // Style reload / annotation init / live-track redraws coalesce cleanly.
  final RefreshGuard _styleGuard = RefreshGuard();
  final RefreshGuard _annGuard = RefreshGuard();
  final RefreshGuard _trackGuard = RefreshGuard();
  DateTime _lastTrackRedraw = DateTime.fromMillisecondsSinceEpoch(0);
  Timer? _trackRedrawTimer;

  Future<void> _refreshOverlays() => _overlaysGuard.run(_refreshOverlaysInner);

  Future<void> _refreshOverlaysInner() async {
    final c = _controller;
    if (c == null) return;
    await _ensureAnnotationLayers();
    await _clearDetailOverlay();
    _basePxWidth.clear();
    _baseMetersWidth.clear();
    for (final id in _layerIds) {
      try {
        await c.removeLayer(id);
      } catch (_) {}
    }
    for (final id in _sourceIds) {
      try {
        await c.removeSource(id);
      } catch (_) {}
    }
    _layerIds.clear();
    _sourceIds.clear();

    if (mounted) {
      setState(() {
        _busy = true;
        _status = 'Rendering maps…';
      });
    }
    var failures = 0;
    String? firstError;
    for (final map in _scope.library.maps) {
      if (!map.visible) continue;
      for (final page in map.pages) {
        try {
          await _addOverlay(c, map, page);
        } catch (e) {
          failures++;
          firstError ??= e.toString().replaceFirst('StateError: ', '');
        }
      }
    }
    if (mounted) {
      setState(() {
        _busy = false;
        _status = failures > 0
            ? '$failures page(s) failed to render'
                  '${firstError != null ? ': $firstError' : ''}'
            : null;
      });
    }
    _lastMapFingerprint = _mapFingerprint();
    _lastDpi = _scope.settings.renderDpi;
  }

  Future<void> _addOverlay(
    MapLibreMapController c,
    GeoMap map,
    GeoMapPage page,
  ) async {
    _validateQuad(
      page.cornerLonLat
          .map((p) => math.Point<double>(p[0], p[1]))
          .toList(),
      page,
    );
    final pdfPath = _scope.library.pdfPath(map);
    final overlay = await _scope.renderService.renderPage(
      pdfPath: pdfPath,
      georef: page.georef,
      dpi: _scope.settings.renderDpi,
    );
    final quad = LatLngQuad(
      topLeft: LatLng(overlay.corners[0].y, overlay.corners[0].x),
      topRight: LatLng(overlay.corners[1].y, overlay.corners[1].x),
      bottomRight: LatLng(overlay.corners[2].y, overlay.corners[2].x),
      bottomLeft: LatLng(overlay.corners[3].y, overlay.corners[3].x),
    );
    _validateQuad(overlay.corners, page);
    final sid = _sourceId(map, page);
    final lid = _layerId(map, page);
    await c.addImageSource(sid, overlay.pngBytes, quad);
    await _addPdfRasterLayer(c, sid, lid, map.opacity);
    _sourceIds.add(sid);
    _layerIds.add(lid);
    final key = _pageKey(map, page);
    _basePxWidth[key] = overlay.width;
    final tl = page.cornerLonLat[0], tr = page.cornerLonLat[1];
    _baseMetersWidth[key] = Geolocator.distanceBetween(
      tl[1],
      tl[0],
      tr[1],
      tr[0],
    );
  }

  /// Adds a PDF raster layer below [_lyrDxfAnchor] so DXF vectors and the
  /// annotation stack stay above both base and high-detail PDF rasters.
  Future<void> _addPdfRasterLayer(
    MapLibreMapController c,
    String sid,
    String lid,
    double opacity,
  ) async {
    final props = RasterLayerProperties(rasterOpacity: opacity);
    try {
      await c.addRasterLayer(sid, lid, props, belowLayerId: _lyrDxfAnchor);
    } catch (_) {
      await c.addRasterLayer(sid, lid, props);
    }
  }

  /// Removes the high-detail overlay for one page (if present).
  Future<void> _removeDetailForPage(GeoMap map, GeoMapPage page) async {
    _detailGen++;
    final c = _controller;
    final sid = '$_detailSrcPrefix${map.id}_${page.pageIndex}';
    final lid = '$_detailLyrPrefix${map.id}_${page.pageIndex}';
    if (!_detailLayerIds.contains(lid) && !_detailSourceIds.contains(sid)) {
      return;
    }
    _detailKey = '';
    if (c == null) return;
    try {
      await c.removeLayer(lid);
    } catch (_) {}
    try {
      await c.removeSource(sid);
    } catch (_) {}
    _detailLayerIds.remove(lid);
    _detailSourceIds.remove(sid);
  }

  /// Removes the high-detail overlay layers/sources (if any).
  Future<void> _clearDetailOverlay({bool bumpGen = true}) async {
    if (bumpGen) _detailGen++;
    final c = _controller;
    _detailKey = '';
    if (c == null) {
      _detailLayerIds.clear();
      _detailSourceIds.clear();
      return;
    }
    for (final id in _detailLayerIds) {
      try {
        await c.removeLayer(id);
      } catch (_) {}
    }
    for (final id in _detailSourceIds) {
      try {
        await c.removeSource(id);
      } catch (_) {}
    }
    _detailLayerIds.clear();
    _detailSourceIds.clear();
  }

  /// Re-renders the visible region at high detail when zoomed in past the
  /// point where the base overlay starts upscaling.
  Future<void> _maybeUpdateDetailOverlay({LatLngBounds? region}) async {
    final c = _controller;
    if (c == null) return;
    if (!_scope.settings.detailZoom) {
      await _clearDetailOverlay();
      return;
    }
    final gen = ++_detailGen;
    try {
      region ??= await c.getVisibleRegion();
      if (gen != _detailGen) return;
      final screenMpp = _metersPerPixel(region);
      if (screenMpp <= 0) return;

      final targets = <DetailTarget>[];
      for (final map in _scope.library.maps) {
        if (!map.visible) continue;
        for (final page in map.pages) {
          final key = _pageKey(map, page);
          final basePx = _basePxWidth[key];
          final baseMeters = _baseMetersWidth[key];
          if (basePx == null || baseMeters == null) continue;
          final baseMpp = baseMeters / basePx;
          if (screenMpp >= baseMpp / 1.5) continue;
          final corners = page.cornerLonLat;
          if (corners.isEmpty) continue;
          final lons = corners.map((p) => p[0]);
          final lats = corners.map((p) => p[1]);
          var minLon = math.max(
            lons.reduce(math.min),
            region.southwest.longitude,
          );
          var maxLon = math.min(
            lons.reduce(math.max),
            region.northeast.longitude,
          );
          var minLat = math.max(
            lats.reduce(math.min),
            region.southwest.latitude,
          );
          var maxLat = math.min(
            lats.reduce(math.max),
            region.northeast.latitude,
          );
          if (maxLon - minLon <= 0 || maxLat - minLat <= 0) continue;
          final mLon = (maxLon - minLon) * 0.25;
          final mLat = (maxLat - minLat) * 0.25;
          minLon = math.max(lons.reduce(math.min), minLon - mLon);
          maxLon = math.min(lons.reduce(math.max), maxLon + mLon);
          minLat = math.max(lats.reduce(math.min), minLat - mLat);
          maxLat = math.min(lats.reduce(math.max), maxLat + mLat);
          final regionMeters = Geolocator.distanceBetween(
            (minLat + maxLat) / 2,
            minLon,
            (minLat + maxLat) / 2,
            maxLon,
          );
          final targetPx = (regionMeters / screenMpp * 1.5).clamp(
            256.0,
            2048.0,
          );
          targets.add(
            DetailTarget(
              map: map,
              page: page,
              minLon: minLon,
              minLat: minLat,
              maxLon: maxLon,
              maxLat: maxLat,
              targetWidthPx: targetPx,
            ),
          );
        }
      }

      if (targets.isEmpty) {
        if (_detailLayerIds.isNotEmpty) await _clearDetailOverlay();
        return;
      }

      final zoomBucket = (math.log(1 / screenMpp) / math.ln2 * 2).round();
      final keyBuf = StringBuffer();
      for (final t in targets) {
        final q = (t.maxLon - t.minLon) / 8;
        if (!q.isFinite || q <= 1e-12) continue;
        keyBuf.write(
          '${t.map.id}_${t.page.pageIndex}_'
          '${(t.minLon / q).round()}_${(t.minLat / q).round()}_'
          '$zoomBucket;',
        );
      }
      final newKey = keyBuf.toString();
      if (newKey.isEmpty) return;
      if (newKey == _detailKey) return;

      final rendered = <DetailTarget, PageOverlay>{};
      for (var i = 0; i < targets.length; i += 2) {
        final batch = targets.sublist(i, math.min(i + 2, targets.length));
        final results = await Future.wait(
          batch.map((t) async {
            try {
              final overlay = await _scope.renderService.renderRegion(
                pdfPath: _scope.library.pdfPath(t.map),
                georef: t.page.georef,
                minLon: t.minLon,
                minLat: t.minLat,
                maxLon: t.maxLon,
                maxLat: t.maxLat,
                targetWidthPx: t.targetWidthPx,
              );
              return MapEntry(t, overlay);
            } catch (e) {
              debugPrint('Patok: detail render failed: $e');
              return null;
            }
          }),
        );
        for (final e in results) {
          if (e != null) rendered[e.key] = e.value;
        }
        if (gen != _detailGen) return;
      }
      if (gen != _detailGen || !mounted) return;

      await _clearDetailOverlay(bumpGen: false);
      if (gen != _detailGen) return;
      for (final entry in rendered.entries) {
        final t = entry.key;
        final overlay = entry.value;
        final sid = '$_detailSrcPrefix${t.map.id}_${t.page.pageIndex}';
        final lid = '$_detailLyrPrefix${t.map.id}_${t.page.pageIndex}';
        final quad = LatLngQuad(
          topLeft: LatLng(overlay.corners[0].y, overlay.corners[0].x),
          topRight: LatLng(overlay.corners[1].y, overlay.corners[1].x),
          bottomRight: LatLng(overlay.corners[2].y, overlay.corners[2].x),
          bottomLeft: LatLng(overlay.corners[3].y, overlay.corners[3].x),
        );
        try {
          await c.addImageSource(sid, overlay.pngBytes, quad);
          await c.addRasterLayer(
            sid,
            lid,
            RasterLayerProperties(rasterOpacity: t.map.opacity),
            belowLayerId: _lyrDxfAnchor,
          );
          _detailSourceIds.add(sid);
          _detailLayerIds.add(lid);
        } catch (e) {
          debugPrint('Patok: detail layer failed: $e');
        }
      }
      _detailKey = newKey;
    } catch (e) {
      debugPrint('Patok: detail overlay failed: $e');
    }
  }

  /// Guards the native map against out-of-range coordinates.
  void _validateQuad(List<math.Point<double>> corners, GeoMapPage page) {
    var minLon = double.infinity, maxLon = -double.infinity;
    var minLat = double.infinity, maxLat = -double.infinity;
    for (final p in corners) {
      final lon = p.x, lat = p.y;
      if (!lon.isFinite || !lat.isFinite) {
        throw StateError(
          'Page "${page.name}" has non-finite coordinates. '
          'Coordinate system: ${page.georef.crsDescription ?? 'unknown'}.',
        );
      }
      minLon = math.min(minLon, lon);
      maxLon = math.max(maxLon, lon);
      minLat = math.min(minLat, lat);
      maxLat = math.max(maxLat, lat);
    }
    final crs = page.georef.crsDescription ?? 'unknown';
    if (minLon < -180 || maxLon > 180 || minLat < -90 || maxLat > 90) {
      throw StateError(
        'Page "${page.name}" coordinates are outside the valid world range '
        '(lon ${minLon.toStringAsFixed(1)}…${maxLon.toStringAsFixed(1)}, '
        'lat ${minLat.toStringAsFixed(1)}…${maxLat.toStringAsFixed(1)}). '
        'Its coordinate system ($crs) is not supported yet.',
      );
    }
    if (maxLon - minLon < 1e-9 || maxLat - minLat < 1e-9) {
      throw StateError(
        'Page "${page.name}" has a degenerate (zero-area) map extent.',
      );
    }
  }

  Future<void> _zoomToMap(GeoMap map) async {
    final c = _controller;
    if (c == null || map.pages.isEmpty) return;
    double minLon = 180, maxLon = -180, minLat = 90, maxLat = -90;
    var hasCorner = false;
    for (final page in map.pages) {
      for (final p in page.cornerLonLat) {
        if (p.length < 2 || !p[0].isFinite || !p[1].isFinite) continue;
        hasCorner = true;
        minLon = math.min(minLon, p[0]);
        maxLon = math.max(maxLon, p[0]);
        minLat = math.min(minLat, p[1]);
        maxLat = math.max(maxLat, p[1]);
      }
    }
    if (!hasCorner ||
        maxLon - minLon < 1e-9 ||
        maxLat - minLat < 1e-9 ||
        minLon < -180 ||
        maxLon > 180 ||
        minLat < -90 ||
        maxLat > 90) {
      return;
    }
    if (_followMe && mounted) setState(() => _followMe = false);
    await c.animateCamera(
      CameraUpdate.newLatLngBounds(
        LatLngBounds(
          southwest: LatLng(minLat, minLon),
          northeast: LatLng(maxLat, maxLon),
        ),
        left: 24,
        top: 24,
        right: 24,
        bottom: 24,
      ),
    );
  }

  // -------------------------------------------------------------- layers

  /// Applies a map's visibility/opacity without re-rendering its PDF pages.
  Future<void> _applyLayerState(GeoMap map) =>
      _overlaysGuard.run(() => _applyLayerStateInner(map));

  Future<void> _applyLayerStateInner(GeoMap map) async {
    final c = _controller;
    if (c == null) return;
    for (final page in map.pages) {
      final sid = _sourceId(map, page);
      final lid = _layerId(map, page);
      final hasLayer = _layerIds.contains(lid);
      if (map.visible && !hasLayer) {
        if (!_sourceIds.contains(sid)) {
          await _refreshOverlaysInner();
          return;
        }
        await _addPdfRasterLayer(c, sid, lid, map.opacity);
        _layerIds.add(lid);
      } else if (!map.visible && hasLayer) {
        try {
          await c.removeLayer(lid);
        } catch (_) {}
        _layerIds.remove(lid);
        await _removeDetailForPage(map, page);
      } else if (map.visible && hasLayer) {
        try {
          await c.setLayerProperties(
            lid,
            RasterLayerProperties(rasterOpacity: map.opacity),
          );
        } catch (_) {
          try {
            await c.removeLayer(lid);
          } catch (_) {}
          _layerIds.remove(lid);
          await _addPdfRasterLayer(c, sid, lid, map.opacity);
          _layerIds.add(lid);
        }
        final dlid = '$_detailLyrPrefix${map.id}_${page.pageIndex}';
        if (_detailLayerIds.contains(dlid)) {
          try {
            await c.setLayerProperties(
              dlid,
              RasterLayerProperties(rasterOpacity: map.opacity),
            );
          } catch (_) {}
        }
      }
    }
    _lastMapFingerprint = _mapFingerprint();
  }

  // ------------------------------------------------- public tab API

  Future<bool> _waitForMapReady() async {
    for (var i = 0; i < 50; i++) {
      if (!mounted) return false;
      if (_controller != null && _styleReady && _annLayersReady) return true;
      await Future.delayed(const Duration(milliseconds: 200));
    }
    return mounted && _controller != null && _styleReady && _annLayersReady;
  }

  /// Re-renders overlays for all visible maps (e.g. after an import).
  Future<void> refreshOverlays() => _refreshOverlays();

  /// Opens a map: renders its overlay if needed, then zooms to it.
  Future<void> openMap(GeoMap map) async {
    var changed = false;
    for (final m in _scope.library.maps) {
      final want = m.id == map.id;
      if (m.visible != want) {
        m.visible = want;
        changed = true;
      }
    }
    if (changed) await _scope.library.save();
    final ready = await _waitForMapReady();
    if (!ready) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Map is not ready yet — try opening the map again.'),
          ),
        );
      }
      return;
    }
    final fingerprintChanged =
        _mapFingerprint() != _lastMapFingerprint ||
        _scope.settings.renderDpi != _lastDpi;
    if (fingerprintChanged || !_sourcesPresent()) {
      await _refreshOverlays();
    }
    await _zoomToMap(map);
  }

  bool _sourcesPresent() {
    if (_controller == null) return false;
    for (final m in _scope.library.maps) {
      if (!m.visible) continue;
      for (final p in m.pages) {
        if (!_sourceIds.contains(_sourceId(m, p))) return false;
      }
    }
    return true;
  }

  /// Opens a DXF import: makes it visible, renders its overlay, zooms to it.
  Future<void> openDxf(DxfImport imp) async {
    if (!imp.visible) {
      imp.visible = true;
      await _scope.library.save();
    }
    final ready = await _waitForMapReady();
    if (!ready) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text(
              'Map is not ready yet — try opening the drawing again.',
            ),
          ),
        );
      }
      return;
    }
    await _refreshDxfOverlays();
    await _zoomToDxf(imp);
  }

  /// Flies to [lon], [lat] (used when tapping saved field items).
  Future<void> jumpToPoint(double lon, double lat, {double zoom = 16}) async {
    final ready = await _waitForMapReady();
    final c = _controller;
    if (!ready || c == null) return;
    if (_followMe && mounted) setState(() => _followMe = false);
    await c.animateCamera(
      CameraUpdate.newLatLngZoom(LatLng(lat, lon), zoom),
    );
  }

  /// Called by the home shell when the Map tab becomes visible.
  Future<void> didBecomeVisible() async {
    _tabVisible.value = true;
    _scope.locationService.startPositionUpdates();
    await _startGps();
    final mapChanged = _mapFingerprint() != _lastMapFingerprint ||
        _scope.settings.renderDpi != _lastDpi;
    final dxfChanged = _dxfFingerprint() != _lastDxfFingerprint;
    if (mapChanged) await _refreshOverlays();
    if (dxfChanged) await _refreshDxfOverlays();
    await _loadFieldData();
    _updateCoordReadout();
    await _redrawAnnotations();
    _maybeUpdateDetailOverlay();
  }

  /// Called by the home shell when the user leaves the Map tab.
  void didBecomeHidden() {
    _tabVisible.value = false;
    _detailDebounce?.cancel();
    _detailGen++;
    _posSub?.cancel();
    _posSub = null;
    if (!_trackRecorder.isRecording.value) {
      _scope.locationService.stopPositionUpdates();
    }
  }

  /// Enters measure mode (idempotent; safe to call when already active).
  void startMeasureMode() {
    if (!_measureMode) _toggleMeasure();
  }

  /// Whether the native map controller is ready (for cross-tab pick flows).
  bool get isMapReady => _controller != null;

  /// Centers the camera on the current GPS position.
  Future<void> goToGps() => _goToGps();

  int _mapFingerprint() {
    final maps = _scope.library.maps;
    var h = maps.length * 31 + 7;
    for (final m in maps) {
      h = h * 31 + m.id.hashCode + (m.visible ? 1 : 0);
      h = h * 31 + (m.opacity * 100).round();
      h = h * 31 + m.pages.length;
    }
    return h;
  }

  int _dxfFingerprint() {
    var h = 7;
    for (final d in _scope.library.dxfImports) {
      h = h * 31 + d.id.hashCode + (d.visible ? 1 : 0);
      h = h * 31 + (d.opacity * 100).round();
      h = h * 31 + _cadLayersFingerprint(d);
    }
    return h;
  }

  static int _cadLayersFingerprint(DxfImport imp) {
    var h = 0;
    for (final e in imp.cadLayers.entries) {
      h = h * 31 + e.key.hashCode + (e.value ? 1 : 0);
    }
    return h;
  }

  void _showLayersSheet() {
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      builder: (ctx) => LayersSheet(
        maps: _scope.library.maps,
        dxfs: _scope.library.dxfImports,
        showGrid: _scope.settings.showUtmGrid,
        onStateChanged: (m) async {
          await _scope.library.save();
          if (mounted) setState(() {});
          await _applyLayerState(m);
        },
        onGridChanged: (v) async {
          await _scope.settings.setShowUtmGrid(v);
          if (mounted) setState(() {});
          await _redrawGrid();
        },
        onZoom: (m) {
          Navigator.pop(ctx);
          _zoomToMap(m);
        },
        onDxfChanged: (d) => onDxfImportChanged(d),
        onDxfCadLayer: (d, layer, v) => onDxfCadLayerChanged(d, layer, v),
        onDxfZoom: (d) {
          Navigator.pop(ctx);
          _zoomToDxf(d);
        },
      ),
    );
  }

  // ---------------------------------------------------------- annotations
  // Stack, bottom -> top:
  //   PDF base -> PDF detail -> [_lyrDxfAnchor] -> DXF layers -> [_lyrGrid] ->
  //   saved measurements -> live track -> measure polygon/line/pts -> waypoints.

  static const _srcDxfAnchor = 'patok_src_dxf_anchor';
  static const _lyrDxfAnchor = 'patok_lyr_dxf_anchor';
  static const _srcGrid = 'patok_src_grid';
  static const _lyrGrid = 'patok_lyr_grid';
  static const _srcMeasurements = 'patok_src_measurements';
  static const _lyrMeasurements = 'patok_lyr_measurements';
  static const _srcTrack = 'patok_src_track';
  static const _lyrTrack = 'patok_lyr_track';
  static const _srcMeasure = 'patok_src_measure';
  static const _lyrMeasureFill = 'patok_lyr_measure_fill';
  static const _lyrMeasureLine = 'patok_lyr_measure_line';
  static const _lyrMeasurePts = 'patok_lyr_measure_pts';
  static const _srcWaypoints = 'patok_src_waypoints';
  static const _lyrWaypoints = 'patok_lyr_waypoints';

  bool _annLayersReady = false;
  bool _styleReady = false;

  static Map<String, dynamic> _emptyFc() => {
        'type': 'FeatureCollection',
        'features': [],
      };

  static Map<String, dynamic> _pointsFc(Iterable<List<double>> lonLat) => {
        'type': 'FeatureCollection',
        'features': [
          for (final p in lonLat)
            {
              'type': 'Feature',
              'geometry': {
                'type': 'Point',
                'coordinates': [p[0], p[1]],
              },
              'properties': {},
            },
        ],
      };

  static Map<String, dynamic> _linesFc(
    Iterable<Iterable<List<double>>> lines,
  ) =>
      {
        'type': 'FeatureCollection',
        'features': [
          for (final line in lines)
            {
              'type': 'Feature',
              'geometry': {
                'type': 'LineString',
                'coordinates': [
                  for (final p in line) [p[0], p[1]],
                ],
              },
              'properties': {},
            },
        ],
      };

  Future<void> _ensureAnnotationLayers() =>
      _annGuard.run(_ensureAnnotationLayersInner);

  Future<void> _ensureAnnotationLayersInner() async {
    final c = _controller;
    if (c == null || _annLayersReady) return;
    try {
      for (final lid in [
        _lyrDxfAnchor,
        _lyrGrid,
        _lyrMeasurements,
        _lyrTrack,
        _lyrMeasureFill,
        _lyrMeasureLine,
        _lyrMeasurePts,
        _lyrWaypoints,
      ]) {
        try {
          await c.removeLayer(lid);
        } catch (_) {}
      }
      for (final sid in [
        _srcDxfAnchor,
        _srcGrid,
        _srcMeasurements,
        _srcTrack,
        _srcMeasure,
        _srcWaypoints,
      ]) {
        try {
          await c.removeSource(sid);
        } catch (_) {}
      }
      await c.addGeoJsonSource(_srcDxfAnchor, _emptyFc());
      await c.addLineLayer(
        _srcDxfAnchor,
        _lyrDxfAnchor,
        const LineLayerProperties(lineOpacity: 0.0),
      );
      await c.addGeoJsonSource(_srcGrid, _emptyFc());
      await c.addLineLayer(
        _srcGrid,
        _lyrGrid,
        const LineLayerProperties(
          lineColor: '#9AA7B2',
          lineWidth: 1.0,
          lineOpacity: 0.45,
        ),
      );
      await c.addGeoJsonSource(_srcMeasurements, _emptyFc());
      await c.addLineLayer(
        _srcMeasurements,
        _lyrMeasurements,
        const LineLayerProperties(lineColor: '#4CAF50', lineWidth: 3.0),
      );
      await c.addGeoJsonSource(_srcTrack, _emptyFc());
      await c.addLineLayer(
        _srcTrack,
        _lyrTrack,
        const LineLayerProperties(lineColor: '#FF6B1A', lineWidth: 4.0),
      );
      await c.addGeoJsonSource(_srcMeasure, _emptyFc());
      await c.addFillLayer(
        _srcMeasure,
        _lyrMeasureFill,
        const FillLayerProperties(
          fillColor: '#FF6B1A',
          fillOpacity: 0.25,
        ),
      );
      await c.addLineLayer(
        _srcMeasure,
        _lyrMeasureLine,
        const LineLayerProperties(lineColor: '#FF6B1A', lineWidth: 4.0),
      );
      await c.addCircleLayer(
        _srcMeasure,
        _lyrMeasurePts,
        const CircleLayerProperties(
          circleRadius: 7.0,
          circleColor: '#FF6B1A',
          circleStrokeWidth: 2.0,
          circleStrokeColor: '#000000',
        ),
      );
      await c.addGeoJsonSource(_srcWaypoints, _emptyFc());
      await c.addCircleLayer(
        _srcWaypoints,
        _lyrWaypoints,
        const CircleLayerProperties(
          circleRadius: 8.0,
          circleColor: '#2196F3',
          circleStrokeWidth: 2.0,
          circleStrokeColor: '#FFFFFF',
        ),
      );
      _annLayersReady = true;
    } catch (e) {
      debugPrint('Patok: annotation layers failed: $e');
      _annLayersReady = false;
    }
  }

  List<Waypoint> _wpsCache = [];
  List<Measurement> _msCache = [];

  Future<void> _loadFieldData() async {
    _wpsCache = await _scope.fieldData.waypoints();
    _msCache = await _scope.fieldData.measurements();
  }

  Future<void> _redrawGrid({LatLngBounds? region}) async {
    final c = _controller;
    if (c == null || !_annLayersReady) return;
    try {
      if (_scope.settings.showUtmGrid) {
        region ??= await c.getVisibleRegion();
        await c.setGeoJsonSource(
          _srcGrid,
          _linesFc(await _utmGrid.lineCoords(region)),
        );
      } else {
        await c.setGeoJsonSource(_srcGrid, _emptyFc());
      }
    } catch (e) {
      debugPrint('Patok: _redrawGrid failed: $e');
    }
  }

  Future<void> _redrawTrack() => _trackGuard.run(_redrawTrackInner);

  Future<void> _redrawTrackInner() async {
    final now = DateTime.now();
    final elapsed = now.difference(_lastTrackRedraw).inMilliseconds;
    if (elapsed < 1000) {
      _trackRedrawTimer ??= Timer(
        Duration(milliseconds: 1000 - elapsed),
        () {
          _trackRedrawTimer = null;
          _redrawTrack();
        },
      );
      return;
    }
    _lastTrackRedraw = now;
    final c = _controller;
    if (c == null || !_annLayersReady) return;
    try {
      final liveTrack = _trackRecorder.livePoints.value;
      await c.setGeoJsonSource(
        _srcTrack,
        liveTrack.length >= 2 ? _linesFc([liveTrack]) : _emptyFc(),
      );
    } catch (e) {
      debugPrint('Patok: _redrawTrack failed: $e');
    }
  }

  Future<void> _redrawFieldData() async {
    final c = _controller;
    if (c == null || !_annLayersReady) return;
    try {
      await c.setGeoJsonSource(
        _srcMeasurements,
        _linesFc(_msCache.map(
          (m) => m.areaSqMeters != null && m.points.length >= 3
              ? [...m.points, m.points.first]
              : m.points,
        )),
      );

      final liveTrack = _trackRecorder.livePoints.value;
      await c.setGeoJsonSource(
        _srcTrack,
        liveTrack.length >= 2 ? _linesFc([liveTrack]) : _emptyFc(),
      );

      if (_measureMode && _measurePoints.isNotEmpty) {
        final pts =
            _measurePoints.map((p) => [p.longitude, p.latitude]).toList();
        final ring = pts.length >= 3 ? [...pts, pts.first] : null;
        await c.setGeoJsonSource(_srcMeasure, {
          'type': 'FeatureCollection',
          'features': [
            if (ring != null)
              {
                'type': 'Feature',
                'geometry': {
                  'type': 'Polygon',
                  'coordinates': [ring],
                },
                'properties': {},
              },
            if (pts.length >= 2)
              {
                'type': 'Feature',
                'geometry': {'type': 'LineString', 'coordinates': pts},
                'properties': {},
              },
            for (final p in pts)
              {
                'type': 'Feature',
                'geometry': {'type': 'Point', 'coordinates': p},
                'properties': {},
              },
          ],
        });
      } else {
        await c.setGeoJsonSource(_srcMeasure, _emptyFc());
      }

      await c.setGeoJsonSource(
        _srcWaypoints,
        _pointsFc(_wpsCache.map((w) => [w.longitude, w.latitude])),
      );
    } catch (e) {
      debugPrint('Patok: _redrawFieldData failed: $e');
    }
  }

  Future<void> _redrawAnnotations() async {
    await _redrawGrid();
    await _redrawFieldData();
  }

  // ---------------------------------------------------------- DXF overlays

  static String _dxfSourceId(String id, int ci) => 'patok_src_dxf_${id}_$ci';
  static String _dxfLabelSourceId(String id, int ci) =>
      'patok_src_dxf_${id}_${ci}_lbl';
  static String _dxfFillId(String id, int ci) =>
      'patok_lyr_dxf_${id}_${ci}_fill';
  static String _dxfLineId(String id, int ci) =>
      'patok_lyr_dxf_${id}_${ci}_line';
  static String _dxfPointId(String id, int ci) =>
      'patok_lyr_dxf_${id}_${ci}_pt';
  static String _dxfLabelId(String id, int ci, [String suffix = '']) =>
      'patok_lyr_dxf_${id}_${ci}_label$suffix';

  final Map<String, DxfOverlayState> _dxfOverlays = {};

  Future<void> _refreshDxfOverlays() =>
      _dxfGuard.run(_refreshDxfOverlaysInner);

  Future<void> _refreshDxfOverlaysInner() async {
    final c = _controller;
    if (c == null || !_styleReady) return;
    await _ensureAnnotationLayers();
    if (!_annLayersReady) return;
    final want = <String, DxfImport>{
      for (final d in _scope.library.dxfImports)
        if (d.visible) d.id: d,
    };
    for (final id in _dxfOverlays.keys.toList()) {
      if (!want.containsKey(id)) await _removeDxfOverlay(id);
    }
    for (final entry in want.entries) {
      final existing = _dxfOverlays[entry.key];
      if (existing == null) {
        await _addDxfOverlay(entry.value);
      } else {
        existing.imp = entry.value;
        if (existing.appliedCadFingerprint !=
            _cadLayersFingerprint(entry.value)) {
          await _updateDxfData(entry.key);
        }
        if (existing.appliedOpacity != entry.value.opacity) {
          await _applyDxfOpacity(entry.value);
        }
      }
    }
    _lastDxfFingerprint = _dxfFingerprint();
  }

  Future<void> _addDxfOverlay(DxfImport imp) async {
    final c = _controller;
    if (c == null || !_styleReady) return;
    if (_dxfOverlays.containsKey(imp.id)) {
      await _removeDxfOverlay(imp.id);
    }
    final Map<String, List<Map<String, dynamic>>> features;
    try {
      features = await readDxfCache(_scope.library.dxfCachePath(imp));
    } catch (e) {
      debugPrint('Patok: DXF cache unreadable for ${imp.id}: $e');
      _dxfError('Could not read the drawing cache for "${imp.name}".');
      return;
    }
    final st = DxfOverlayState(imp)
      ..chunks = [
        for (final chunk in chunkDxfFeatures(features)) DxfChunk.analyze(chunk),
      ];
    if (st.chunks.isEmpty) {
      _dxfError('No visible features found in "${imp.name}".');
      return;
    }
    _dxfOverlays[imp.id] = st;
    try {
      for (var ci = 0; ci < st.chunks.length; ci++) {
        final chunk = st.chunks[ci];
        if (chunk.hasGeometry) {
          final sid = _dxfSourceId(imp.id, ci);
          await c.addGeoJsonSource(sid, chunk.geometryGeoJson(imp.cadLayers));
          st.sourceIds.add(sid);
          if (chunk.hasFills) {
            final lid = _dxfFillId(imp.id, ci);
            await c.addFillLayer(
              sid,
              lid,
              FillLayerProperties(
                fillColor: const ['to-color', ['get', 'color'], '#FFFFFF'],
                fillOpacity: 0.35 * imp.opacity,
              ),
              belowLayerId: _lyrGrid,
              filter: const [
                '==',
                ['get', 'kind'],
                'fill',
              ],
            );
            st.layerIds.add(lid);
            st.fillLayerIds.add(lid);
          }
          if (chunk.hasLines) {
            final lid = _dxfLineId(imp.id, ci);
            await c.addLineLayer(
              sid,
              lid,
              LineLayerProperties(
                lineColor: const ['to-color', ['get', 'color'], '#FFFFFF'],
                lineWidth: 2.0,
                lineOpacity: imp.opacity,
              ),
              belowLayerId: _lyrGrid,
              filter: const [
                '==',
                ['get', 'kind'],
                'line',
              ],
            );
            st.layerIds.add(lid);
            st.lineLayerIds.add(lid);
          }
          if (chunk.hasPoints) {
            final lid = _dxfPointId(imp.id, ci);
            await c.addCircleLayer(
              sid,
              lid,
              CircleLayerProperties(
                circleColor: const ['to-color', ['get', 'color'], '#FFFFFF'],
                circleRadius: 5.0,
                circleStrokeWidth: 1.5,
                circleStrokeColor: '#000000',
                circleOpacity: imp.opacity,
              ),
              belowLayerId: _lyrGrid,
              filter: const [
                '==',
                ['get', 'kind'],
                'point',
              ],
            );
            st.layerIds.add(lid);
            st.pointLayerIds.add(lid);
          }
        }
        if (chunk.hasLabels) {
          try {
            final lsid = _dxfLabelSourceId(imp.id, ci);
            await c.addGeoJsonSource(lsid, chunk.labelGeoJson(imp.cadLayers));
            st.sourceIds.add(lsid);
            st.labelSourceChunks.add(ci);
            for (final ll in chunk.labelLayers) {
              final lid = _dxfLabelId(imp.id, ci, ll.suffix);
              await c.addSymbolLayer(
                lsid,
                lid,
                SymbolLayerProperties(
                  textField: const ['get', 'text'],
                  textFont: const [dxfGlyphFontName],
                  textSize: ll.size,
                  textRotate: const [
                    'coalesce',
                    ['get', 'rotation'],
                    0,
                  ],
                  textColor: '#FFFFFF',
                  textHaloColor: '#000000',
                  textHaloWidth: 1.5,
                  textOpacity: imp.opacity,
                ),
                belowLayerId: _lyrGrid,
                filter: ll.filter,
              );
              st.layerIds.add(lid);
              st.labelLayerIds.add(lid);
            }
          } catch (e) {
            debugPrint('Patok: DXF labels skipped for ${imp.id}#$ci: $e');
          }
        }
      }
      st.appliedOpacity = imp.opacity;
      st.appliedCadFingerprint = _cadLayersFingerprint(imp);
    } catch (e) {
      debugPrint('Patok: adding DXF overlay failed: $e');
      await _removeDxfOverlay(imp.id);
      _dxfError('Could not display "${imp.name}" on the map.');
    }
  }

  void _dxfError(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message)),
    );
  }

  Future<void> _removeDxfOverlay(String id) async {
    final c = _controller;
    final st = _dxfOverlays.remove(id);
    if (c == null || st == null) return;
    for (final lid in st.layerIds.reversed) {
      try {
        await c.removeLayer(lid);
      } catch (_) {}
    }
    for (final sid in st.sourceIds) {
      try {
        await c.removeSource(sid);
      } catch (_) {}
    }
  }

  Future<void> _updateDxfData(String id, {String? onlyCadLayer}) async {
    final c = _controller;
    final st = _dxfOverlays[id];
    if (c == null || st == null) return;
    try {
      await Future.wait([
        for (var ci = 0; ci < st.chunks.length; ci++) ...[
          if (st.chunks[ci].hasGeometry &&
              (onlyCadLayer == null ||
                  st.chunks[ci].geometryByCadLayer.containsKey(onlyCadLayer)))
            c.setGeoJsonSource(
              _dxfSourceId(id, ci),
              st.chunks[ci].geometryGeoJson(st.imp.cadLayers),
            ),
          if (st.labelSourceChunks.contains(ci) &&
              (onlyCadLayer == null ||
                  st.chunks[ci].labelsByCadLayer.containsKey(onlyCadLayer)))
            c.setGeoJsonSource(
              _dxfLabelSourceId(id, ci),
              st.chunks[ci].labelGeoJson(st.imp.cadLayers),
            ),
        ],
      ]);
      st.appliedCadFingerprint = _cadLayersFingerprint(st.imp);
    } catch (e) {
      debugPrint('Patok: DXF data update failed: $e');
      _dxfError('Could not update the drawing "${st.imp.name}".');
    }
  }

  Future<void> _applyDxfOpacity(DxfImport imp) async {
    final c = _controller;
    final st = _dxfOverlays[imp.id];
    if (c == null || st == null) return;
    try {
      await Future.wait([
        for (final lid in st.fillLayerIds)
          c.setLayerProperties(
            lid,
            FillLayerProperties(fillOpacity: 0.35 * imp.opacity),
          ),
        for (final lid in st.lineLayerIds)
          c.setLayerProperties(
            lid,
            LineLayerProperties(lineOpacity: imp.opacity),
          ),
        for (final lid in st.pointLayerIds)
          c.setLayerProperties(
            lid,
            CircleLayerProperties(circleOpacity: imp.opacity),
          ),
        for (final lid in st.labelLayerIds)
          c.setLayerProperties(
            lid,
            SymbolLayerProperties(textOpacity: imp.opacity),
          ),
      ]);
      st.appliedOpacity = imp.opacity;
    } catch (e) {
      debugPrint('Patok: DXF opacity failed: $e');
    }
  }

  Future<void> _zoomToDxf(DxfImport imp) async {
    final c = _controller;
    if (c == null) return;
    final plan = planDxfZoom(imp.bounds);
    if (plan is DxfZoomInvalid) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Could not zoom to "${imp.name}": ${plan.reason}'),
          ),
        );
      }
      return;
    }
    if (_followMe && mounted) setState(() => _followMe = false);
    try {
      switch (plan) {
        case DxfZoomPoint(:final lon, :final lat, :final zoom):
          await c.animateCamera(
            CameraUpdate.newLatLngZoom(LatLng(lat, lon), zoom),
          );
        case DxfZoomBounds(
            :final minLon,
            :final minLat,
            :final maxLon,
            :final maxLat,
          ):
          await c.animateCamera(
            CameraUpdate.newLatLngBounds(
              LatLngBounds(
                southwest: LatLng(minLat, minLon),
                northeast: LatLng(maxLat, maxLon),
              ),
              left: 24,
              top: 24,
              right: 24,
              bottom: 24,
            ),
          );
        case DxfZoomInvalid():
          return;
      }
    } catch (e) {
      debugPrint('Patok: zoom to DXF failed: $e');
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Could not zoom to "${imp.name}".')),
        );
      }
    }
  }

  /// Called by the layers sheet when a CAD layer is toggled.
  Future<void> onDxfCadLayerChanged(
    DxfImport imp,
    String cadLayer,
    bool visible,
  ) =>
      _dxfGuard.run(
        () => _onDxfCadLayerChangedInner(imp, cadLayer, visible),
      );

  Future<void> _onDxfCadLayerChangedInner(
    DxfImport imp,
    String cadLayer,
    bool visible,
  ) async {
    imp.cadLayers[cadLayer] = visible;
    await _scope.library.save();
    await _updateDxfData(imp.id, onlyCadLayer: cadLayer);
    _lastDxfFingerprint = _dxfFingerprint();
  }

  /// Called by the layers sheet for import-level visibility/opacity.
  Future<void> onDxfImportChanged(DxfImport imp) =>
      _dxfGuard.run(() => _onDxfImportChangedInner(imp));

  Future<void> _onDxfImportChangedInner(DxfImport imp) async {
    await _scope.library.save();
    if (imp.visible && !_dxfOverlays.containsKey(imp.id)) {
      await _addDxfOverlay(imp);
    } else if (!imp.visible) {
      await _removeDxfOverlay(imp.id);
    } else {
      await _applyDxfOpacity(imp);
    }
    _lastDxfFingerprint = _dxfFingerprint();
    if (mounted) setState(() {});
  }

  // ---------------------------------------------------------- point picking

  Completer<LatLng?>? _pickCompleter;
  String _pickPrompt = '';

  bool get _picking => _pickCompleter != null;

  /// Whether a one-shot pick is currently active.
  bool get isPicking => _picking;

  /// Shows the crosshair with a confirm bar; completes with the screen-center
  /// LatLng, or null if cancelled, already picking, or the map isn't ready.
  Future<LatLng?> pickPoint({String prompt = 'Pick a point'}) {
    if (_pickCompleter != null || _controller == null) {
      return Future.value(null);
    }
    _pickCompleter = Completer<LatLng?>();
    setState(() => _pickPrompt = prompt);
    return _pickCompleter!.future;
  }

  Future<void> _confirmPick() async {
    final pt = await _mapCenter();
    _pickCompleter?.complete(pt);
    _pickCompleter = null;
    if (mounted) setState(() {});
  }

  void _cancelPick() {
    _pickCompleter?.complete(null);
    _pickCompleter = null;
    if (mounted) setState(() {});
  }

  /// Public cancel for cross-tab flows (see [isPicking]).
  void cancelPick() => _cancelPick();

  // -------------------------------------------------------------- measure

  void _toggleMeasure() {
    setState(() {
      _measureMode = !_measureMode;
      _measurePoints.clear();
    });
    _redrawFieldData();
  }

  Future<void> _onMapClick(math.Point<double> point, LatLng latLng) async {
    if (_measureMode) {
      HapticFeedback.lightImpact();
      setState(() => _measurePoints.add(latLng));
      await _redrawFieldData();
      return;
    }
    final mpp = _metersPerPx.value;
    if (mpp <= 0 || _wpsCache.isEmpty) return;
    final thresholdMeters = 28 * mpp;
    Waypoint? best;
    var bestDist = double.infinity;
    for (final w in _wpsCache) {
      final d = Geolocator.distanceBetween(
        latLng.latitude,
        latLng.longitude,
        w.latitude,
        w.longitude,
      );
      if (d < thresholdMeters && d < bestDist) {
        best = w;
        bestDist = d;
      }
    }
    if (best != null && mounted) _openWaypointSheet(best);
  }

  Future<void> _openWaypointSheet(Waypoint wp) {
    return showWaypointSheet(
      context,
      wp: wp,
      coordFormat: _scope.settings.coordFormat,
      onCenter: () {
        _controller?.moveCamera(
          CameraUpdate.newLatLng(LatLng(wp.latitude, wp.longitude)),
        );
      },
      onRename: (name) async {
        if (!mounted) return;
        final prev = wp.name;
        wp.name = name;
        try {
          await _scope.fieldData.saveWaypoints(_wpsCache);
          await _redrawFieldData();
        } catch (_) {
          wp.name = prev;
          if (mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(
                content: Text('Couldn\'t rename waypoint — please try again'),
              ),
            );
          }
        }
      },
      onDelete: () async {
        if (!mounted) return;
        final idx = _wpsCache.indexWhere((e) => e.id == wp.id);
        _wpsCache.removeWhere((w) => w.id == wp.id);
        try {
          await _scope.fieldData.saveWaypoints(_wpsCache);
        } catch (_) {
          if (idx >= 0) {
            _wpsCache.insert(idx.clamp(0, _wpsCache.length), wp);
          }
          if (mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(
                content: Text('Couldn\'t delete waypoint — please try again'),
              ),
            );
          }
          return;
        }
        await _redrawFieldData();
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text('Waypoint "${wp.name}" deleted'),
              action: SnackBarAction(
                label: 'Undo',
                onPressed: () async {
                  if (!_wpsCache.any((e) => e.id == wp.id)) {
                    _wpsCache.insert(idx.clamp(0, _wpsCache.length), wp);
                    await _scope.fieldData.saveWaypoints(_wpsCache);
                    await _redrawFieldData();
                  }
                },
              ),
            ),
          );
        }
      },
    );
  }

  Future<LatLng?> _mapCenter() async {
    final c = _controller;
    if (c == null) return null;
    try {
      final r = await c.getVisibleRegion();
      return LatLng(
        (r.southwest.latitude + r.northeast.latitude) / 2,
        (r.southwest.longitude + r.northeast.longitude) / 2,
      );
    } catch (_) {
      return null;
    }
  }

  /// Crosshair: add a measure point exactly at the screen center.
  Future<void> _addMeasurePointAtCenter() async {
    final center = await _mapCenter();
    if (center == null || !mounted) return;
    HapticFeedback.lightImpact();
    setState(() {
      if (!_measureMode) {
        _measureMode = true;
        _measurePoints.clear();
      }
      _measurePoints.add(center);
    });
    await _redrawFieldData();
  }

  /// Crosshair: drop a planned waypoint exactly at the screen center.
  Future<void> _addWaypointAtCenter() async {
    final center = await _mapCenter();
    if (center == null || !mounted) return;
    final name = await showNameDialog(
      context,
      title: 'Waypoint name',
      hint: 'Waypoint ${_wpsCache.length + 1}',
    );
    if (name == null || name.trim().isEmpty || !mounted) return;
    final wp = Waypoint(
      id: _uuid.v4(),
      name: name,
      longitude: center.longitude,
      latitude: center.latitude,
      note: 'Placed from map',
    );
    _wpsCache.add(wp);
    try {
      await _scope.fieldData.saveWaypoints(_wpsCache);
    } catch (_) {
      _wpsCache.removeLast();
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Couldn\'t save waypoint — please try again'),
          ),
        );
      }
      return;
    }
    await _redrawFieldData();
    HapticFeedback.mediumImpact();
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Waypoint "$name" added')),
      );
    }
  }

  void _maybeShowCompassNudge(Position p) {
    if (_compassNudgeShown || _showCompassNudge) return;
    final poorHeading = !p.hasHeadingAccuracy || p.headingAccuracy > 30;
    if (poorHeading && p.speed > 0.5) {
      _compassNudgeShown = true;
      if (mounted) setState(() => _showCompassNudge = true);
    }
  }

  double get _measureLength {
    var total = 0.0;
    for (var i = 1; i < _measurePoints.length; i++) {
      total += Geolocator.distanceBetween(
        _measurePoints[i - 1].latitude,
        _measurePoints[i - 1].longitude,
        _measurePoints[i].latitude,
        _measurePoints[i].longitude,
      );
    }
    return total;
  }

  double get _measureArea {
    if (_measurePoints.length < 3) return 0;
    return polygonAreaSqMeters(
      _measurePoints.map((p) => [p.longitude, p.latitude]).toList(),
    );
  }

  Future<void> _saveMeasurement() async {
    if (_measurePoints.length < 2) return;
    final base = 'Measurement ${_measurePoints.length} pts';
    var name = base;
    var n = 2;
    while (_msCache.any((m) => m.name == name)) {
      name = '$base ($n)';
      n++;
    }
    _msCache.add(
      Measurement(
        id: _uuid.v4(),
        name: name,
        points: _measurePoints.map((p) => [p.longitude, p.latitude]).toList(),
        lengthMeters: _measureLength,
        areaSqMeters: _measurePoints.length >= 3 ? _measureArea : null,
      ),
    );
    try {
      await _scope.fieldData.saveMeasurements(_msCache);
    } catch (_) {
      _msCache.removeLast();
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Couldn\'t save measurement — please try again'),
          ),
        );
      }
      return;
    }
    if (mounted) {
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('Measurement saved')));
    }
    _toggleMeasure();
  }

  // ----------------------------------------------------------------- gps

  Future<void> _goToGps() async {
    if (_followMe) {
      setState(() => _followMe = false);
      return;
    }
    var pos = _lastGps.value ?? await _scope.locationService.currentPosition();
    if (pos == null) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('No GPS fix yet')));
      }
      return;
    }
    if (!_hasLocationPermission && mounted) {
      setState(() => _hasLocationPermission = true);
    }
    setState(() => _followMe = true);
    await _controller?.animateCamera(
      CameraUpdate.newLatLngZoom(LatLng(pos.latitude, pos.longitude), 16),
    );
  }

  Future<void> _resetNorth() async {
    await _controller?.animateCamera(CameraUpdate.bearingTo(0));
  }

  // ----------------------------------------------------------- readout

  double _metersPerPixel(LatLngBounds region) {
    final mq = MediaQuery.of(context);
    final widthPx = mq.size.width * mq.devicePixelRatio;
    final heightPx = mq.size.height * mq.devicePixelRatio;
    if (widthPx <= 0 || heightPx <= 0) return 0;

    final bearing = _controller?.cameraPosition?.bearing ?? 0.0;
    final rad = bearing * math.pi / 180.0;
    final cosB = math.cos(rad).abs();
    final sinB = math.sin(rad).abs();
    final effW = widthPx * cosB + heightPx * sinB;
    final effH = widthPx * sinB + heightPx * cosB;
    if (effW <= 0 || effH <= 0) return 0;

    final midLat =
        (region.northeast.latitude + region.southwest.latitude) / 2;
    final midLon =
        (region.northeast.longitude + region.southwest.longitude) / 2;
    final widthMeters = Geolocator.distanceBetween(
      midLat,
      region.southwest.longitude,
      midLat,
      region.northeast.longitude,
    );
    final heightMeters = Geolocator.distanceBetween(
      region.southwest.latitude,
      midLon,
      region.northeast.latitude,
      midLon,
    );
    final dLon =
        (region.northeast.longitude - region.southwest.longitude).abs();
    if (dLon >= 179 || widthMeters <= 0) {
      return heightMeters > 0 ? heightMeters / effH : 0;
    }
    final mppX = widthMeters / effW;
    final mppY = heightMeters > 0 ? heightMeters / effH : mppX;
    final mpp = math.min(mppX, mppY);
    return mpp.isFinite && mpp > 0 ? mpp : 0;
  }

  DateTime _lastMppRefresh = DateTime.fromMillisecondsSinceEpoch(0);

  Future<LatLngBounds?> _visibleRegion() async {
    final c = _controller;
    if (c == null) return null;
    try {
      return await c.getVisibleRegion();
    } catch (_) {
      return null;
    }
  }

  Future<void> _refreshMetersPerPx({LatLngBounds? region}) async {
    final c = _controller;
    if (c == null || !mounted) return;
    try {
      region ??= await c.getVisibleRegion();
      final mpp = _metersPerPixel(region);
      if (mpp > 0) _metersPerPx.value = mpp;
    } catch (_) {}
  }

  void _updateCoordReadout() {
    final gps = _lastGps.value;
    final double lon, lat;
    if (gps != null) {
      lon = gps.longitude;
      lat = gps.latitude;
    } else {
      final target = _controller?.cameraPosition?.target;
      if (target == null) return;
      lon = target.longitude;
      lat = target.latitude;
    }
    _coordText.value = formatCoords(lon, lat, _scope.settings.coordFormat);
  }

  // ----------------------------------------------------------------- ui

  @override
  Widget build(BuildContext context) {
    final hasAnyLayer = _scope.library.maps.isNotEmpty ||
        _scope.library.dxfImports.isNotEmpty;
    return Scaffold(
      body: Stack(
        children: [
          if (_styleJson != null)
            MapLibreMap(
              styleString: _styleJson!,
              myLocationEnabled: _hasLocationPermission,
              myLocationRenderMode: _hasLocationPermission
                  ? MyLocationRenderMode.compass
                  : MyLocationRenderMode.normal,
              myLocationTrackingMode: _followMe
                  ? MyLocationTrackingMode.tracking
                  : MyLocationTrackingMode.none,
              onCameraTrackingDismissed: () {
                if (_followMe && mounted) setState(() => _followMe = false);
              },
              initialCameraPosition: const CameraPosition(
                target: LatLng(-6.2, 106.8), // Jakarta; moves on first import
                zoom: 5,
              ),
              onMapCreated: (c) => _controller = c,
              onStyleLoadedCallback: _onStyleLoaded,
              onMapClick: _onMapClick,
              onCameraMove: (_) {
                _detailDebounce?.cancel();
                _detailGen++;
                final now = DateTime.now();
                if (now.difference(_lastMppRefresh).inMilliseconds > 400) {
                  _lastMppRefresh = now;
                  _refreshMetersPerPx();
                }
              },
              onCameraIdle: () async {
                final region = await _visibleRegion();
                _refreshMetersPerPx(region: region);
                _updateCoordReadout();
                _redrawGrid(region: region);
                _detailDebounce?.cancel();
                _detailDebounce = Timer(
                  const Duration(milliseconds: 250),
                  () => _maybeUpdateDetailOverlay(region: region),
                );
              },
            )
          else
            const Center(child: CircularProgressIndicator()),
          // Top stack: app bar, optional recording pill, optional compass nudge.
          SafeArea(
            bottom: false,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(12, 12, 12, 0),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 16,
                      vertical: 12,
                    ),
                    decoration: BoxDecoration(
                      color: PatokTheme.surface.withValues(alpha: 0.92),
                      borderRadius: BorderRadius.circular(14),
                    ),
                    child: Row(
                      children: [
                        const Icon(Icons.map, color: PatokTheme.accent, size: 20),
                        const SizedBox(width: 10),
                        Text(
                          _measureMode ? 'Measure: tap the map' : 'Patok',
                          style: Theme.of(context).textTheme.titleMedium,
                        ),
                      ],
                    ),
                  ),
                  ValueListenableBuilder<bool>(
                    valueListenable: _trackRecorder.isRecording,
                    builder: (context, recording, _) => recording
                        ? Padding(
                            padding: const EdgeInsets.only(top: 8),
                            child: RecPill(
                              onTap: widget.onOpenField,
                              visible: _tabVisible,
                            ),
                          )
                        : const SizedBox.shrink(),
                  ),
                  if (_showCompassNudge)
                    Padding(
                      padding: const EdgeInsets.only(top: 8),
                      child: Card(
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 12,
                            vertical: 4,
                          ),
                          child: Row(
                            children: [
                              const Icon(
                                Icons.explore_outlined,
                                color: PatokTheme.accent,
                              ),
                              const SizedBox(width: 10),
                              const Expanded(
                                child: Text(
                                  'Heading accuracy is low — wave your phone in a '
                                  'figure-8 to calibrate the compass.',
                                  style: TextStyle(fontSize: 13),
                                ),
                              ),
                              IconButton(
                                icon: const Icon(Icons.close, size: 18),
                                tooltip: 'Dismiss',
                                onPressed: () =>
                                    setState(() => _showCompassNudge = false),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
          // Crosshair placement mode (precision mode or one-shot picker).
          if (_precisionMode || _picking)
            const IgnorePointer(
              child: Center(child: Crosshair()),
            ),
          // Empty state when no maps or DXF drawings are imported yet.
          if (!hasAnyLayer)
            Center(
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 48),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Container(
                      width: 76,
                      height: 76,
                      decoration: BoxDecoration(
                        color: PatokTheme.accent.withValues(alpha: 0.15),
                        borderRadius: const BorderRadius.only(
                          topLeft: Radius.circular(24),
                          topRight: Radius.circular(24),
                          bottomLeft: Radius.circular(24),
                          bottomRight: Radius.circular(7),
                        ),
                      ),
                      child: const Icon(
                        Icons.map_outlined,
                        color: PatokTheme.accent,
                        size: 36,
                      ),
                    ),
                    const SizedBox(height: 18),
                    Text(
                      'No map open yet',
                      style: Theme.of(context).textTheme.titleMedium,
                    ),
                    const SizedBox(height: 6),
                    Text(
                      'Import a georeferenced PDF or DXF to start working offline.',
                      textAlign: TextAlign.center,
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                    const SizedBox(height: 18),
                    FilledButton.icon(
                      onPressed: widget.onBrowseMaps,
                      icon: const Icon(Icons.folder_open),
                      label: const Text('Browse library'),
                    ),
                  ],
                ),
              ),
            ),
          // Right-side FABs.
          SafeArea(
            child: Align(
              alignment: Alignment.centerRight,
              child: Padding(
                padding: const EdgeInsets.only(right: 12),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    FloatingActionButton.small(
                      heroTag: 'gps',
                      tooltip: 'Follow my location',
                      backgroundColor: _followMe ? PatokTheme.accent : null,
                      onPressed: _goToGps,
                      child: const Icon(Icons.my_location),
                    ),
                    const SizedBox(height: 10),
                    FloatingActionButton.small(
                      heroTag: 'north',
                      tooltip: 'Reset north',
                      onPressed: _resetNorth,
                      child: const Icon(Icons.navigation),
                    ),
                    const SizedBox(height: 10),
                    FloatingActionButton.small(
                      heroTag: 'layers',
                      onPressed: _showLayersSheet,
                      child: const Icon(Icons.layers),
                    ),
                    const SizedBox(height: 10),
                    FloatingActionButton.small(
                      heroTag: 'measure',
                      backgroundColor: _measureMode ? PatokTheme.accent : null,
                      onPressed: _toggleMeasure,
                      child: const Icon(Icons.straighten),
                    ),
                    const SizedBox(height: 10),
                    FloatingActionButton.small(
                      heroTag: 'precision',
                      backgroundColor:
                          _precisionMode ? PatokTheme.accent : null,
                      tooltip: 'Crosshair placement',
                      onPressed: () =>
                          setState(() => _precisionMode = !_precisionMode),
                      child: const Icon(Icons.center_focus_strong),
                    ),
                    if (_precisionMode) ...[
                      const SizedBox(height: 10),
                      FloatingActionButton.small(
                        heroTag: 'pMeasure',
                        tooltip: 'Add measure point at crosshair',
                        onPressed: _addMeasurePointAtCenter,
                        child: const Icon(Icons.add),
                      ),
                      const SizedBox(height: 10),
                      FloatingActionButton.small(
                        heroTag: 'pWaypoint',
                        tooltip: 'Add waypoint at crosshair',
                        onPressed: _addWaypointAtCenter,
                        child: const Icon(Icons.place),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
          // One-shot point picker bar (sits above the bottom bar).
          if (_picking)
            Positioned(
              left: 12,
              right: 12,
              bottom: 108,
              child: SafeArea(
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 8,
                  ),
                  decoration: BoxDecoration(
                    color: PatokTheme.surface.withValues(alpha: 0.95),
                    borderRadius: BorderRadius.circular(14),
                  ),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(
                          _pickPrompt,
                          style: Theme.of(context).textTheme.bodyMedium,
                        ),
                      ),
                      TextButton(
                        onPressed: _cancelPick,
                        child: const Text('Cancel'),
                      ),
                      const SizedBox(width: 4),
                      FilledButton.icon(
                        onPressed: _confirmPick,
                        icon: const Icon(Icons.check),
                        label: const Text('Pick'),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          // Bottom: scale bar + measure panel or coordinate readout.
          Align(
            alignment: Alignment.bottomCenter,
            child: SafeArea(
              child: Padding(
                padding: const EdgeInsets.all(12),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Padding(
                      padding: const EdgeInsets.only(left: 4, bottom: 8),
                      child: ScaleBar(metersPerPx: _metersPerPx),
                    ),
                    _measureMode
                        ? MeasurePanel(
                            lengthMeters: _measureLength,
                            areaSqMeters: _measureArea,
                            points: _measurePoints,
                            onUndo: () async {
                              if (_measurePoints.isNotEmpty) {
                                setState(() => _measurePoints.removeLast());
                                await _redrawFieldData();
                              }
                            },
                            onSave: _saveMeasurement,
                            onClose: _toggleMeasure,
                          )
                        : GpsBar(
                            coordText: _coordText,
                            position: _lastGps,
                            satellites: _gnssService.satellites,
                            busy: _busy,
                            status: _status,
                            visible: _tabVisible,
                          ),
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

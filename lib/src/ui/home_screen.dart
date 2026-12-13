import 'dart:async';
import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';

import '../dxf/dxf_import.dart';
import '../models.dart';
import '../share_intent_service.dart';
import '../theme.dart';
import '../update_service.dart';
import 'app_scope.dart';
import 'dxf_import_screen.dart';
import 'field_screen.dart';
import 'import_screen.dart';
import 'library_screen.dart';
import 'map_screen.dart';
import 'update_sheet.dart';

/// App shell: bottom navigation (Map | Library | Field) like the approved
/// mockup. Opens on the Library tab so the app doesn't dump the user
/// straight into the map.
class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  /// Library first: the map tab is one tap away, but the app opens on
  /// the library / main menu.
  int _index = 1;
  final _mapKey = GlobalKey<MapScreenState>();
  final _fieldKey = GlobalKey<FieldScreenState>();

  MapScreenState? get _mapState => _mapKey.currentState;

  @override
  void initState() {
    super.initState();
    // Startup checks after the first frame: crashed-track recovery +
    // daily update check. Never block launch with modal dialogs.
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted) return;
      final scope = AppScope.of(context);
      final recovered = await scope.trackRecorder.recoverCrashedTrack();
      if (recovered != null && mounted) {
        try {
          final ms = await scope.fieldData.measurements();
          if (!ms.any((m) => m.id == recovered.id)) {
            ms.add(recovered);
            await scope.fieldData.saveMeasurements(ms);
          }
          _fieldKey.currentState?.refresh();
          if (mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(
                content: Text(
                  'Recovered unsaved track "${recovered.name}" '
                  '(${recovered.points.length} pts)',
                ),
              ),
            );
          }
        } catch (_) {}
      }

      final info = await maybeAutoCheckUpdate();
      if (!mounted || info == null) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Update available: Patok ${info.version}'),
          action: SnackBarAction(
            label: 'View',
            onPressed: () => showUpdateSheet(context, info),
          ),
          duration: const Duration(seconds: 8),
        ),
      );
    });
    // "Open with Patok": a PDF or DXF shared from another app. Cold-start
    // shares are buffered natively and delivered on first listen; later shares
    // arrive live on the same stream.
    _shareSub = ShareIntentService().sharedFileStream.listen(
      (path) {
        if (mounted) _importShared(path);
      },
      onError: (Object e) {
        if (!mounted) return;
        final msg = e is PlatformException
            ? (e.message ?? 'Could not open the shared file')
            : e.toString();
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(msg)),
        );
      },
    );
  }

  StreamSubscription<String>? _shareSub;

  /// Imports a PDF or DXF shared from another app, then opens it on the map.
  Future<void> _importShared(String path) async {
    final lower = path.toLowerCase();
    try {
      if (lower.endsWith('.pdf')) {
        final map = await Navigator.push<GeoMap>(
          context,
          MaterialPageRoute(builder: (_) => ImportScreen(sharedPath: path)),
        );
        if (map != null && mounted) _openMap(map);
      } else if (lower.endsWith('.dxf')) {
        final flow = DxfImportFlow();
        var useShared = true;
        while (mounted) {
          final result = await Navigator.push<dynamic>(
            context,
            MaterialPageRoute(
              builder: (_) => DxfImportScreen(
                flow: flow,
                sharedPath: useShared ? path : null,
              ),
            ),
          );
          useShared = false;
          if (result is DxfImport) {
            if (mounted) _openDxf(result);
            break;
          }
          if (result is DxfPickRequested) {
            final pt = await _pickPointOnMap(result.prompt);
            if (pt != null) {
              flow.setRealPosition(result.pointIndex, pt.lon, pt.lat);
            }
            continue;
          }
          break;
        }
      } else {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text('Patok can only open PDF or DXF files'),
            ),
          );
        }
      }
    } finally {
      // Always clean up the disposable native share cache copy.
      try {
        final f = File(path);
        if (await f.exists()) await f.delete();
      } catch (_) {}
    }
  }

  @override
  void dispose() {
    _shareSub?.cancel();
    super.dispose();
  }

  void _openMap(GeoMap map) {
    _onTab(0);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _mapState?.openMap(map);
    });
  }

  void _openDxf(DxfImport imp) {
    _onTab(0);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _mapState?.openDxf(imp);
    });
  }

  void _jumpToPoint(double lon, double lat) {
    _onTab(0);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _mapState?.jumpToPoint(lon, lat);
    });
  }

  /// Map-tab point picker for DXF grid calibration: switches to the Map
  /// tab, waits for the native map, and completes with the picked
  /// position (or null if cancelled / unavailable).
  Future<({double lon, double lat})?> _pickPointOnMap(String prompt) async {
    _onTab(0);
    var ready = false;
    var statusShown = false;
    final statusTimer = Timer(const Duration(seconds: 1), () {
      if (!ready && mounted) {
        statusShown = true;
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Waiting for the map…'),
            duration: Duration(seconds: 10),
          ),
        );
      }
    });
    try {
      for (var i = 0; i < 50; i++) {
        if (_mapState?.isMapReady ?? false) {
          ready = true;
          break;
        }
        await Future.delayed(const Duration(milliseconds: 200));
      }
    } finally {
      statusTimer.cancel();
    }
    if (statusShown && mounted) {
      ScaffoldMessenger.of(context).hideCurrentSnackBar();
    }
    if (!ready) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Map isn\'t ready yet — please try again'),
          ),
        );
      }
      return null;
    }
    final pt = await _mapState?.pickPoint(prompt: prompt);
    if (pt == null) return null;
    return (lon: pt.longitude, lat: pt.latitude);
  }

  void _goToGps() {
    _onTab(0);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _mapState?.goToGps();
    });
  }

  void _startMeasure() {
    _onTab(0);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _mapState?.startMeasureMode();
    });
  }

  void _goToLibrary() => _onTab(1);

  void _onTab(int i) {
    // A tab switch away from the map cancels an active point pick so the
    // caller (DXF grid calibration) never hangs.
    if (i != 0 && (_mapState?.isPicking ?? false)) {
      _mapState?.cancelPick();
    }
    // Leaving the Map tab hides it: the map's GPS-bar and recording
    // timers only run while the tab is visible.
    if (i != 0) {
      _mapState?.didBecomeHidden();
    }
    setState(() => _index = i);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (i == 0) {
        _mapState?.didBecomeVisible();
      } else if (i == 2) {
        _fieldKey.currentState?.refresh();
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: IndexedStack(
        index: _index,
        children: [
          MapScreen(
              key: _mapKey, onBrowseMaps: _goToLibrary, onOpenField: () => _onTab(2)),
          LibraryScreen(
            onOpenMap: _openMap,
            onOpenDxf: _openDxf,
            onPickPointOnMap: _pickPointOnMap,
          ),
          FieldScreen(
            key: _fieldKey,
            onGoToGps: _goToGps,
            onMeasure: _startMeasure,
            onJumpToPoint: _jumpToPoint,
          ),
        ],
      ),
      bottomNavigationBar: BottomNavigationBar(
        currentIndex: _index,
        onTap: _onTab,
        backgroundColor: PatokTheme.surface,
        selectedItemColor: PatokTheme.accent,
        unselectedItemColor: PatokTheme.onSurfaceDim,
        type: BottomNavigationBarType.fixed,
        items: const [
          BottomNavigationBarItem(
            icon: Icon(Icons.map_outlined),
            activeIcon: Icon(Icons.map),
            label: 'Map',
          ),
          BottomNavigationBarItem(
            icon: Icon(Icons.folder_outlined),
            activeIcon: Icon(Icons.folder),
            label: 'Library',
          ),
          BottomNavigationBarItem(
            icon: Icon(Icons.build_outlined),
            activeIcon: Icon(Icons.build),
            label: 'Field',
          ),
        ],
      ),
    );
  }
}

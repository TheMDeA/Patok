import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:uuid/uuid.dart';

import '../formatters.dart';
import '../models.dart';
import '../services.dart';
import '../theme.dart';
import '../waypoint_averaging.dart';
import 'app_scope.dart';
import 'average_waypoint_sheet.dart';
import 'settings_screen.dart';

const _uuid = Uuid();

/// Field tools: tool launcher (my location, add waypoint, average waypoint,
/// measure, record track), partial-track recovery card, and saved items.
class FieldScreen extends StatefulWidget {
  const FieldScreen({
    super.key,
    required this.onGoToGps,
    required this.onMeasure,
    this.onJumpToPoint,
  });

  /// Switch to the Map tab and center on GPS.
  final VoidCallback onGoToGps;

  /// Switch to the Map tab in measure mode.
  final VoidCallback onMeasure;

  /// Switch to the Map tab centered on a saved point.
  final void Function(double lon, double lat)? onJumpToPoint;

  @override
  State<FieldScreen> createState() => FieldScreenState();
}

/// Asks for a name, prefilled with [hint]. Save stays disabled while the
/// name is empty, so waypoints and tracks can never be saved unnamed.
Future<String?> askFieldName(BuildContext context, String hint) =>
    showNameDialog(context, title: 'Name', hint: hint);

class FieldScreenState extends State<FieldScreen> {
  List<Waypoint> _waypoints = [];
  List<Measurement> _measurements = [];
  bool _loading = true;
  bool _gpsBusy = false;
  late final SettingsService _settings;

  @override
  void initState() {
    super.initState();
    _settings = AppScope.of(context).settings..addListener(_onSettingsChanged);
    _reload();
  }

  @override
  void dispose() {
    _settings.removeListener(_onSettingsChanged);
    super.dispose();
  }

  void _onSettingsChanged() {
    if (mounted) setState(() {});
  }

  /// Reload lists from disk. Called by the home shell when the Field tab
  /// becomes visible.
  Future<void> refresh() => _reload();

  Future<void> _reload() async {
    final store = AppScope.of(context).fieldData;
    final wps = await store.waypoints();
    final ms = await store.measurements();
    if (mounted) {
      setState(() {
        _waypoints = wps;
        _measurements = ms;
        _loading = false;
      });
    }
  }

  Future<bool> _saveWaypoints(List<Waypoint> wps) async {
    try {
      await AppScope.of(context).fieldData.saveWaypoints(wps);
      return true;
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
              content:
                  Text('Couldn\'t save waypoints — please try again')),
        );
      }
      return false;
    }
  }

  Future<bool> _saveMeasurements(List<Measurement> ms) async {
    try {
      await AppScope.of(context).fieldData.saveMeasurements(ms);
      return true;
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
              content: Text(
                  'Couldn\'t save measurements — please try again')),
        );
      }
      return false;
    }
  }

  Future<void> _addWaypointAtGps() async {
    if (_gpsBusy) return;
    setState(() => _gpsBusy = true);
    try {
      final scope = AppScope.of(context);
      final pos = await scope.locationService.currentPosition(
        maxLastKnownAge: const Duration(seconds: 10),
      );
      if (pos == null) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('No GPS fix yet')),
          );
        }
        return;
      }
      if (!mounted) return;
      final name =
          await askFieldName(context, 'Waypoint ${_waypoints.length + 1}');
      if (name == null || name.isEmpty || !mounted) return;
      final wps = List<Waypoint>.of(_waypoints)
        ..add(Waypoint(
          id: _uuid.v4(),
          name: name,
          longitude: pos.longitude,
          latitude: pos.latitude,
        ));
      if (!await _saveWaypoints(wps)) return;
      await _reload();
    } finally {
      if (mounted) setState(() => _gpsBusy = false);
    }
  }

  Future<void> _averageWaypoint() async {
    if (_gpsBusy) return;
    setState(() => _gpsBusy = true);
    final scope = AppScope.of(context);
    final averager = WaypointAverager(scope.locationService);
    try {
      final result = await showAverageWaypointSheet(context, averager);
      if (result == null || !mounted) return;
      final name =
          await askFieldName(context, 'Waypoint ${_waypoints.length + 1}');
      if (name == null || name.isEmpty || !mounted) return;
      final wps = List<Waypoint>.of(_waypoints)
        ..add(Waypoint(
          id: _uuid.v4(),
          name: name,
          longitude: result.longitude,
          latitude: result.latitude,
          note: 'Averaged from ${result.fixCount} fixes '
              '(±${result.precisionMeters.toStringAsFixed(1)} m)',
        ));
      if (!await _saveWaypoints(wps)) return;
      await _reload();
    } finally {
      averager.dispose();
      if (mounted) setState(() => _gpsBusy = false);
    }
  }

  Future<void> _toggleTrack() async {
    final scope = AppScope.of(context);
    final recorder = scope.trackRecorder;
    if (recorder.isRecording.value) {
      final name = await askFieldName(
          context, 'Track ${DateTime.now().toIso8601String().substring(0, 10)}');
      if (name == null || name.isEmpty) return; // keep recording
      final track = await recorder.stop(name);
      if (track != null) {
        final ms = await scope.fieldData.measurements();
        ms.add(track);
        if (await _saveMeasurements(ms) && mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('Track saved')),
          );
        }
      } else if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Track too short — discarded')),
        );
      }
      await _reload();
    } else {
      try {
        await recorder.start();
      } catch (e) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(e.toString())),
          );
        }
      }
    }
    if (mounted) setState(() {});
  }

  Future<void> _savePartialTrack() async {
    final scope = AppScope.of(context);
    final recorder = scope.trackRecorder;
    final name = await askFieldName(
        context, 'Track ${DateTime.now().toIso8601String().substring(0, 10)}');
    if (name == null || name.isEmpty || !mounted) return;
    final track = await recorder.savePartial(name);
    if (track != null) {
      final ms = await scope.fieldData.measurements();
      ms.add(track);
      if (await _saveMeasurements(ms) && mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Partial track saved')),
        );
      }
    } else if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Track too short — discarded')),
      );
    }
    await _reload();
  }

  Future<void> _exportFieldData(String format) async {
    if (_waypoints.isEmpty && _measurements.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('No waypoints or measurements to export')),
      );
      return;
    }
    final content = format == 'gpx'
        ? exportFieldDataAsGpx(_waypoints, _measurements)
        : exportFieldDataAsGeoJson(_waypoints, _measurements);
    await Clipboard.setData(ClipboardData(text: content));
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            '${format == 'gpx' ? 'GPX' : 'GeoJSON'} copied to clipboard',
          ),
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final scope = AppScope.of(context);
    final recorder = scope.trackRecorder;
    final coordFormat = scope.settings.coordFormat;
    return Scaffold(
      appBar: AppBar(
        title: const Text('Field tools'),
        actions: [
          PopupMenuButton<String>(
            icon: const Icon(Icons.share_outlined),
            tooltip: 'Export field data',
            onSelected: _exportFieldData,
            itemBuilder: (_) => const [
              PopupMenuItem(
                value: 'gpx',
                child: Text('Export GPX (copy)'),
              ),
              PopupMenuItem(
                value: 'geojson',
                child: Text('Export GeoJSON (copy)'),
              ),
            ],
          ),
          IconButton(
            icon: const Icon(Icons.settings_outlined),
            tooltip: 'Settings',
            onPressed: () async {
              await Navigator.push(
                context,
                MaterialPageRoute(
                    builder: (_) => const SettingsScreen()),
              );
              if (mounted) setState(() {});
              await _reload();
            },
          ),
        ],
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : ListView(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 96),
              children: [
                Container(
                  padding: const EdgeInsets.all(20),
                  decoration: const BoxDecoration(
                    color: PatokTheme.accent,
                    borderRadius: BorderRadius.only(
                      topLeft: Radius.circular(22),
                      topRight: Radius.circular(22),
                      bottomLeft: Radius.circular(22),
                      bottomRight: Radius.circular(7),
                    ),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text(
                        'Ready for the field',
                        style: TextStyle(
                          fontSize: 20,
                          fontWeight: FontWeight.w700,
                          color: Colors.black,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        'Tools stay quiet until you need them — '
                        'nothing records without an explicit start.',
                        style: TextStyle(
                          fontSize: 12,
                          color: Colors.black.withValues(alpha: 0.75),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 12),
                // Recording indicator.
                ValueListenableBuilder<bool>(
                  valueListenable: recorder.isRecording,
                  builder: (context, recording, _) {
                    if (!recording) return const SizedBox.shrink();
                    return Container(
                      margin: const EdgeInsets.only(bottom: 12),
                      padding: const EdgeInsets.all(14),
                      decoration: BoxDecoration(
                        color: Colors.red.withValues(alpha: 0.12),
                        borderRadius: BorderRadius.circular(14),
                        border: Border.all(
                            color: Colors.red.withValues(alpha: 0.4)),
                      ),
                      child: Row(
                        children: [
                          const Icon(Icons.fiber_manual_record,
                              color: Colors.red, size: 18),
                          const SizedBox(width: 10),
                          Expanded(
                            child: ValueListenableBuilder<int>(
                              valueListenable: recorder.pointCount,
                              builder: (context, n, _) => Text(
                                'Recording track… $n points',
                                style: Theme.of(context).textTheme.titleMedium,
                              ),
                            ),
                          ),
                          TextButton(
                            onPressed: () => recorder.cancel().then((_) {
                              if (mounted) setState(() {});
                            }),
                            child: const Text('Discard'),
                          ),
                        ],
                      ),
                    );
                  },
                ),
                // Interrupted/unsaved partial track recovery card.
                ValueListenableBuilder<bool>(
                  valueListenable: recorder.hasUnsavedTrack,
                  builder: (context, unsaved, _) {
                    if (!unsaved || recorder.isRecording.value) {
                      return const SizedBox.shrink();
                    }
                    return Container(
                      margin: const EdgeInsets.only(bottom: 12),
                      padding: const EdgeInsets.all(14),
                      decoration: BoxDecoration(
                        color: Colors.amber.withValues(alpha: 0.14),
                        borderRadius: BorderRadius.circular(14),
                        border: Border.all(
                            color: Colors.amber.withValues(alpha: 0.45)),
                      ),
                      child: Row(
                        children: [
                          const Icon(Icons.warning_amber_rounded,
                              color: Colors.amber, size: 20),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Text(
                              'Unsaved track (${recorder.pointCount.value} pts)',
                              style: Theme.of(context).textTheme.titleSmall,
                            ),
                          ),
                          TextButton(
                            onPressed: () => recorder.discardPartial(),
                            child: const Text('Discard'),
                          ),
                          FilledButton(
                            onPressed: _savePartialTrack,
                            child: const Text('Save'),
                          ),
                        ],
                      ),
                    );
                  },
                ),
                _ToolTile(
                  icon: Icons.my_location,
                  title: 'My location',
                  subtitle: 'Center GPS on the active map',
                  onTap: widget.onGoToGps,
                ),
                _ToolTile(
                  icon: Icons.add_location_alt,
                  title: 'Add waypoint',
                  subtitle: _gpsBusy
                      ? 'Waiting for GPS fix…'
                      : 'Note the current GPS position',
                  onTap: _addWaypointAtGps,
                ),
                _ToolTile(
                  icon: Icons.adjust,
                  title: 'Average waypoint',
                  subtitle: 'Stand still — average fixes for precision',
                  onTap: _averageWaypoint,
                ),
                _ToolTile(
                  icon: Icons.straighten,
                  title: 'Measure',
                  subtitle: 'Distance on the map',
                  onTap: widget.onMeasure,
                ),
                ValueListenableBuilder<bool>(
                  valueListenable: recorder.isRecording,
                  builder: (context, recording, _) => _ToolTile(
                    icon: recording
                        ? Icons.stop_circle_outlined
                        : Icons.route_outlined,
                    title: recording ? 'Stop track' : 'Record track',
                    subtitle: recording
                        ? 'Finish and save the GPS track'
                        : 'Explicit start, pause-free, explicit stop',
                    highlighted: recording,
                    onTap: _toggleTrack,
                  ),
                ),
                const SizedBox(height: 20),
                _SectionHeader('WAYPOINTS (${_waypoints.length})'),
                const SizedBox(height: 8),
                if (_waypoints.isEmpty)
                  Text(
                    'No waypoints yet.',
                    style: Theme.of(context).textTheme.bodySmall,
                  )
                else
                  ..._waypoints.map((w) => Card(
                        child: ListTile(
                          leading: const Icon(Icons.place,
                              color: PatokTheme.accent),
                          title: Text(w.name),
                          subtitle: Text(
                            formatCoords(w.longitude, w.latitude, coordFormat) +
                                (w.note != null ? '\n${w.note}' : ''),
                          ),
                          onTap: widget.onJumpToPoint == null
                              ? null
                              : () => widget.onJumpToPoint!(
                                  w.longitude, w.latitude),
                          trailing: IconButton(
                            icon: const Icon(Icons.delete_outline),
                            onPressed: () async {
                              final messenger = ScaffoldMessenger.of(context);
                              final idx = _waypoints.indexOf(w);
                              final wps = List<Waypoint>.of(_waypoints)
                                ..removeWhere((e) => e.id == w.id);
                              if (!await _saveWaypoints(wps)) return;
                              await _reload();
                              messenger.showSnackBar(
                                SnackBar(
                                  content:
                                      Text('Waypoint "${w.name}" deleted'),
                                  action: SnackBarAction(
                                    label: 'Undo',
                                    onPressed: () async {
                                      final restored =
                                          List<Waypoint>.of(_waypoints);
                                      if (!restored.any((e) => e.id == w.id)) {
                                        restored.insert(
                                          idx.clamp(0, restored.length),
                                          w,
                                        );
                                      }
                                      if (!await _saveWaypoints(restored)) {
                                        return;
                                      }
                                      await _reload();
                                    },
                                  ),
                                ),
                              );
                            },
                          ),
                        ),
                      )),
                const SizedBox(height: 16),
                _SectionHeader('MEASUREMENTS (${_measurements.length})'),
                const SizedBox(height: 8),
                if (_measurements.isEmpty)
                  Text(
                    'No measurements yet.',
                    style: Theme.of(context).textTheme.bodySmall,
                  )
                else
                  ..._measurements.map((m) => Card(
                        child: ListTile(
                          leading: const Icon(Icons.straighten,
                              color: PatokTheme.accent),
                          title: Text(m.name),
                          subtitle: Text(
                            '${formatLength(m.lengthMeters)} • ${m.points.length} points'
                            '${m.areaSqMeters != null ? ' • ${formatArea(m.areaSqMeters!)}' : ''}',
                          ),
                          onTap: widget.onJumpToPoint == null || m.points.isEmpty
                              ? null
                              : () => widget.onJumpToPoint!(
                                  m.points.first[0], m.points.first[1]),
                          trailing: IconButton(
                            icon: const Icon(Icons.delete_outline),
                            onPressed: () async {
                              final messenger = ScaffoldMessenger.of(context);
                              final idx = _measurements.indexOf(m);
                              final ms = List<Measurement>.of(_measurements)
                                ..removeWhere((e) => e.id == m.id);
                              if (!await _saveMeasurements(ms)) return;
                              await _reload();
                              messenger.showSnackBar(
                                SnackBar(
                                  content: Text('"${m.name}" deleted'),
                                  action: SnackBarAction(
                                    label: 'Undo',
                                    onPressed: () async {
                                      final restored =
                                          List<Measurement>.of(_measurements);
                                      if (!restored.any((e) => e.id == m.id)) {
                                        restored.insert(
                                          idx.clamp(0, restored.length),
                                          m,
                                        );
                                      }
                                      if (!await _saveMeasurements(restored)) {
                                        return;
                                      }
                                      await _reload();
                                    },
                                  ),
                                ),
                              );
                            },
                          ),
                        ),
                      )),
              ],
            ),
    );
  }
}

class _SectionHeader extends StatelessWidget {
  const _SectionHeader(this.text);
  final String text;

  @override
  Widget build(BuildContext context) {
    return Text(
      text,
      style: Theme.of(context).textTheme.bodySmall?.copyWith(
            letterSpacing: 1.2,
            fontWeight: FontWeight.w800,
          ),
    );
  }
}

class _ToolTile extends StatelessWidget {
  const _ToolTile({
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.onTap,
    this.highlighted = false,
  });
  final IconData icon;
  final String title;
  final String subtitle;
  final VoidCallback onTap;
  final bool highlighted;

  @override
  Widget build(BuildContext context) {
    return Card(
      color: highlighted
          ? PatokTheme.accent.withValues(alpha: 0.15)
          : null,
      child: ListTile(
        leading: Container(
          width: 42,
          height: 42,
          decoration: BoxDecoration(
            color: PatokTheme.accent.withValues(alpha: 0.15),
            borderRadius: BorderRadius.circular(12),
          ),
          child: Icon(icon, color: PatokTheme.accent),
        ),
        title: Text(title),
        subtitle: Text(subtitle),
        trailing: const Icon(Icons.chevron_right),
        onTap: onTap,
      ),
    );
  }
}

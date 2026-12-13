import 'dart:convert';

import 'package:material_ui/material_ui.dart';

import 'dxf/dxf_crs.dart';
import 'geopdf/georef.dart';
import 'models.dart';

/// Formats a byte count into B / KB / MB.
String formatBytes(int bytes) {
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
  return '${(bytes / 1024 / 1024).toStringAsFixed(1)} MB';
}

/// Formats a distance in meters as `m` or `km`.
String formatLength(double meters) => meters < 1000
    ? '${meters.toStringAsFixed(1)} m'
    : '${(meters / 1000).toStringAsFixed(2)} km';

/// Formats an area in square meters as `m²` or `ha`.
String formatArea(double sqMeters) => sqMeters < 10000
    ? '${sqMeters.toStringAsFixed(0)} m²'
    : '${(sqMeters / 10000).toStringAsFixed(2)} ha';

/// Formats WGS84 coordinates according to the user's preferred format
/// (`'utm'` or `'latlon'`).
String formatCoords(double lon, double lat, String coordFormat) {
  if (coordFormat == 'latlon') {
    return '${lat.toStringAsFixed(5)}, ${lon.toStringAsFixed(5)}';
  }
  return formatUtm(lon, lat);
}

/// Human-readable label for a DXF coordinate reference system.
String formatDxfCrs(DxfCrs crs) => switch (crs) {
      DxfUtm(:var zone, :var southernHemisphere) =>
        'UTM $zone${southernHemisphere ? 'S' : 'N'}',
      DxfLocalGrid(:var name) => name,
    };

/// Prompts for a non-empty trimmed name, disposing the underlying
/// [TextEditingController] cleanly when the dialog closes.
Future<String?> showNameDialog(
  BuildContext context, {
  required String title,
  required String hint,
}) {
  return showDialog<String>(
    context: context,
    builder: (_) => _NameDialog(title: title, hint: hint),
  );
}

class _NameDialog extends StatefulWidget {
  const _NameDialog({required this.title, required this.hint});
  final String title;
  final String hint;

  @override
  State<_NameDialog> createState() => _NameDialogState();
}

class _NameDialogState extends State<_NameDialog> {
  late final TextEditingController _ctrl;
  late bool _canSave;

  @override
  void initState() {
    super.initState();
    _ctrl = TextEditingController(text: widget.hint);
    _canSave = widget.hint.trim().isNotEmpty;
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(widget.title),
      content: TextField(
        controller: _ctrl,
        autofocus: true,
        decoration: const InputDecoration(hintText: 'Name'),
        onChanged: (v) {
          final next = v.trim().isNotEmpty;
          if (next != _canSave) setState(() => _canSave = next);
        },
        onSubmitted: (_) {
          if (_canSave) Navigator.pop(context, _ctrl.text.trim());
        },
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed:
              _canSave ? () => Navigator.pop(context, _ctrl.text.trim()) : null,
          child: const Text('Save'),
        ),
      ],
    );
  }
}

String _xmlEscape(String s) => s
    .replaceAll('&', '&amp;')
    .replaceAll('<', '&lt;')
    .replaceAll('>', '&gt;')
    .replaceAll('"', '&quot;')
    .replaceAll("'", '&apos;');

/// Exports saved waypoints and measurements/tracks as GPX 1.1 XML.
String exportFieldDataAsGpx(
  List<Waypoint> waypoints,
  List<Measurement> measurements,
) {
  final sb = StringBuffer()
    ..writeln('<?xml version="1.0" encoding="UTF-8"?>')
    ..writeln('<gpx version="1.1" creator="Patok" '
        'xmlns="http://www.topografix.com/GPX/1/1">');
  for (final w in waypoints) {
    sb.writeln('  <wpt lat="${w.latitude}" lon="${w.longitude}">');
    sb.writeln('    <name>${_xmlEscape(w.name)}</name>');
    if (w.note != null && w.note!.isNotEmpty) {
      sb.writeln('    <desc>${_xmlEscape(w.note!)}</desc>');
    }
    sb.writeln('    <time>${w.createdAt.toUtc().toIso8601String()}</time>');
    sb.writeln('  </wpt>');
  }
  for (final m in measurements) {
    sb.writeln('  <trk>');
    sb.writeln('    <name>${_xmlEscape(m.name)}</name>');
    final desc = m.areaSqMeters != null
        ? 'Length ${formatLength(m.lengthMeters)}, Area ${formatArea(m.areaSqMeters!)}'
        : 'Length ${formatLength(m.lengthMeters)}';
    sb.writeln('    <desc>${_xmlEscape(desc)}</desc>');
    sb.writeln('    <trkseg>');
    final pts = m.areaSqMeters != null && m.points.length >= 3
        ? [...m.points, m.points.first]
        : m.points;
    for (final p in pts) {
      if (p.length >= 2) {
        sb.writeln('      <trkpt lat="${p[1]}" lon="${p[0]}" />');
      }
    }
    sb.writeln('    </trkseg>');
    sb.writeln('  </trk>');
  }
  sb.writeln('</gpx>');
  return sb.toString();
}

/// Exports saved waypoints and measurements/tracks as a GeoJSON
/// FeatureCollection.
String exportFieldDataAsGeoJson(
  List<Waypoint> waypoints,
  List<Measurement> measurements,
) {
  final features = <Map<String, dynamic>>[
    for (final w in waypoints)
      {
        'type': 'Feature',
        'geometry': {
          'type': 'Point',
          'coordinates': [w.longitude, w.latitude],
        },
        'properties': {
          'id': w.id,
          'kind': 'waypoint',
          'name': w.name,
          if (w.note != null) 'note': w.note,
          'createdAt': w.createdAt.toUtc().toIso8601String(),
        },
      },
    for (final m in measurements)
      {
        'type': 'Feature',
        'geometry': m.areaSqMeters != null && m.points.length >= 3
            ? {
                'type': 'Polygon',
                'coordinates': [
                  [...m.points, m.points.first],
                ],
              }
            : {
                'type': 'LineString',
                'coordinates': m.points,
              },
        'properties': {
          'id': m.id,
          'kind': 'measurement',
          'name': m.name,
          'lengthMeters': m.lengthMeters,
          if (m.areaSqMeters != null) 'areaSqMeters': m.areaSqMeters,
          'createdAt': m.createdAt.toUtc().toIso8601String(),
        },
      },
  ];
  return const JsonEncoder.withIndent('  ').convert({
    'type': 'FeatureCollection',
    'features': features,
  });
}

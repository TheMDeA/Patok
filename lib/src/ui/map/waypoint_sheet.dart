import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../formatters.dart';
import '../../models.dart';
import '../../theme.dart';

/// Shows details and quick actions (center, rename, delete) for a tapped
/// waypoint on the map.
Future<void> showWaypointSheet(
  BuildContext context, {
  required Waypoint wp,
  required String coordFormat,
  required VoidCallback onCenter,
  required Future<void> Function(String newName) onRename,
  required Future<void> Function() onDelete,
}) {
  return showModalBottomSheet<void>(
    context: context,
    builder: (ctx) => SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 16, 20, 20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Icon(Icons.place, color: PatokTheme.accent, size: 28),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        wp.name,
                        style: const TextStyle(
                          fontSize: 18,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      if (wp.note != null && wp.note!.isNotEmpty)
                        Text(
                          wp.note!,
                          style: TextStyle(
                            color: PatokTheme.onSurfaceDim,
                            fontSize: 13,
                          ),
                        ),
                    ],
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Row(
              children: [
                Expanded(
                  child: Text(
                    formatCoords(wp.longitude, wp.latitude, coordFormat),
                    style: TextStyle(
                      color: PatokTheme.onSurfaceDim,
                      fontSize: 13,
                    ),
                  ),
                ),
                IconButton(
                  tooltip: 'Copy coordinates',
                  icon: const Icon(Icons.copy, size: 20),
                  onPressed: () {
                    Clipboard.setData(ClipboardData(
                      text:
                          '${wp.latitude.toStringAsFixed(6)}, ${wp.longitude.toStringAsFixed(6)}',
                    ));
                    ScaffoldMessenger.of(ctx).showSnackBar(
                      const SnackBar(content: Text('Coordinates copied')),
                    );
                  },
                ),
              ],
            ),
            const Divider(),
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceEvenly,
              children: [
                TextButton.icon(
                  icon: const Icon(Icons.center_focus_strong),
                  label: const Text('Center'),
                  onPressed: () {
                    Navigator.pop(ctx);
                    onCenter();
                  },
                ),
                TextButton.icon(
                  icon: const Icon(Icons.edit_outlined),
                  label: const Text('Rename'),
                  onPressed: () async {
                    final name = await showNameDialog(
                      ctx,
                      title: 'Waypoint name',
                      hint: wp.name,
                    );
                    if (!ctx.mounted) return;
                    Navigator.pop(ctx);
                    if (name == null || name.isEmpty) return;
                    await onRename(name);
                  },
                ),
                TextButton.icon(
                  icon: const Icon(Icons.delete_outline),
                  label: const Text('Delete'),
                  style: TextButton.styleFrom(
                    foregroundColor: Colors.redAccent,
                  ),
                  onPressed: () async {
                    Navigator.pop(ctx);
                    await onDelete();
                  },
                ),
              ],
            ),
          ],
        ),
      ),
    ),
  );
}

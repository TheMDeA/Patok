import 'dart:io';

import 'package:material_ui/material_ui.dart';

import '../dxf/dxf_import.dart';
import '../formatters.dart';
import '../models.dart';
import '../theme.dart';
import '../update_service.dart';
import 'app_scope.dart';

/// Storage manager: per-map disk usage (PDF + cached thumbnail), per-drawing
/// usage (DXF + geometry cache), and cached update APKs.
class StorageScreen extends StatefulWidget {
  const StorageScreen({super.key});

  @override
  State<StorageScreen> createState() => _StorageScreenState();
}

class _MapUsage {
  _MapUsage(this.map, this.pdfBytes, this.thumbBytes);
  final GeoMap map;
  final int pdfBytes;
  final int thumbBytes;
  int get total => pdfBytes + thumbBytes;
}

class _DxfUsage {
  _DxfUsage(this.drawing, this.dxfBytes, this.cacheBytes);
  final DxfImport drawing;
  final int dxfBytes;
  final int cacheBytes;
  int get total => dxfBytes + cacheBytes;
}

class _StorageScreenState extends State<StorageScreen> {
  List<_MapUsage> _usage = [];
  List<_DxfUsage> _dxfUsage = [];
  int _updateApkBytes = 0;
  bool _loading = true;
  bool _clearing = false;
  bool _clearingApk = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _reload();
    });
  }

  Future<int> _sizeOf(File f) async {
    try {
      return await f.exists() ? await f.length() : 0;
    } catch (_) {
      return 0;
    }
  }

  Future<void> _reload() async {
    if (!mounted) return;
    setState(() => _loading = true);
    final scope = AppScope.of(context);
    final usage = <_MapUsage>[];
    for (final m in scope.library.maps) {
      final pdfBytes = await _sizeOf(File(scope.library.pdfPath(m)));
      final thumbBytes =
          await _sizeOf(await scope.thumbnailService.thumbnailFile(m.id));
      usage.add(_MapUsage(m, pdfBytes, thumbBytes));
    }
    usage.sort((a, b) => b.total.compareTo(a.total));
    final dxfUsage = <_DxfUsage>[];
    for (final d in scope.library.dxfImports) {
      final dxfBytes = await _sizeOf(File(scope.library.dxfPath(d)));
      final cacheBytes =
          await _sizeOf(File(scope.library.dxfCachePath(d)));
      dxfUsage.add(_DxfUsage(d, dxfBytes, cacheBytes));
    }
    dxfUsage.sort((a, b) => b.total.compareTo(a.total));
    final updateBytes = await cachedUpdateBytes();
    if (mounted) {
      setState(() {
        _usage = usage;
        _dxfUsage = dxfUsage;
        _updateApkBytes = updateBytes;
        _loading = false;
      });
    }
  }

  Future<void> _clearThumbnails() async {
    final scope = AppScope.of(context);
    setState(() => _clearing = true);
    try {
      for (final u in _usage) {
        await scope.thumbnailService.deleteThumbnail(u.map.id);
      }
      PaintingBinding.instance.imageCache.clear();
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
              content: Text('Cached previews cleared — they rebuild '
                  'automatically')),
        );
      }
    } finally {
      if (mounted) {
        setState(() => _clearing = false);
        await _reload();
      }
    }
  }

  Future<void> _clearUpdateApks() async {
    setState(() => _clearingApk = true);
    try {
      await pruneOldApks();
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Cached update installer cleared')),
        );
      }
    } finally {
      if (mounted) {
        setState(() => _clearingApk = false);
        await _reload();
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final mapsTotal = _usage.fold<int>(0, (s, u) => s + u.total);
    final dxfTotal = _dxfUsage.fold<int>(0, (s, u) => s + u.total);
    final total = mapsTotal + dxfTotal + _updateApkBytes;
    final thumbs = _usage.fold<int>(0, (s, u) => s + u.thumbBytes);
    return Scaffold(
      appBar: AppBar(title: const Text('Storage')),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : ListView(
              padding: const EdgeInsets.all(12),
              children: [
                Card(
                  child: Padding(
                    padding: const EdgeInsets.all(16),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text('Total storage',
                            style: Theme.of(context).textTheme.titleMedium),
                        const SizedBox(height: 4),
                        Text(
                          formatBytes(total),
                          style: Theme.of(context)
                              .textTheme
                              .headlineSmall
                              ?.copyWith(color: PatokTheme.accent),
                        ),
                        const SizedBox(height: 4),
                        Text(
                          'Maps ${formatBytes(mapsTotal)} · DXF ${formatBytes(dxfTotal)}'
                          '${_updateApkBytes > 0 ? ' · Updates ${formatBytes(_updateApkBytes)}' : ''}',
                          style: Theme.of(context).textTheme.bodySmall,
                        ),
                        const SizedBox(height: 12),
                        SizedBox(
                          width: double.infinity,
                          child: FilledButton.tonalIcon(
                            onPressed: _clearing || thumbs == 0
                                ? null
                                : _clearThumbnails,
                            icon: _clearing
                                ? const SizedBox(
                                    width: 16,
                                    height: 16,
                                    child: CircularProgressIndicator(
                                        strokeWidth: 2),
                                  )
                                : const Icon(Icons.cleaning_services_outlined),
                            label: Text(
                                'Clear cached previews (${formatBytes(thumbs)})'),
                          ),
                        ),
                        if (_updateApkBytes > 0) ...[
                          const SizedBox(height: 8),
                          SizedBox(
                            width: double.infinity,
                            child: OutlinedButton.icon(
                              onPressed:
                                  _clearingApk ? null : _clearUpdateApks,
                              icon: _clearingApk
                                  ? const SizedBox(
                                      width: 16,
                                      height: 16,
                                      child: CircularProgressIndicator(
                                          strokeWidth: 2),
                                    )
                                  : const Icon(Icons.delete_sweep_outlined),
                              label: Text(
                                  'Clear cached updates (${formatBytes(_updateApkBytes)})'),
                            ),
                          ),
                        ],
                        const SizedBox(height: 4),
                        Text(
                          'Previews rebuild automatically when you open '
                          'the library.',
                          style: Theme.of(context).textTheme.bodySmall,
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 8),
                for (final u in _usage)
                  Card(
                    child: ListTile(
                      leading: const Icon(Icons.map_outlined,
                          color: PatokTheme.accent),
                      title: Text(u.map.name,
                          maxLines: 1, overflow: TextOverflow.ellipsis),
                      subtitle: Text(
                          'Map file ${formatBytes(u.pdfBytes)} · Preview ${formatBytes(u.thumbBytes)}'),
                      trailing: Text(
                        formatBytes(u.total),
                        style: const TextStyle(fontWeight: FontWeight.w600),
                      ),
                    ),
                  ),
                if (_usage.isEmpty && _dxfUsage.isEmpty)
                  const Padding(
                    padding: EdgeInsets.all(24),
                    child: Center(
                        child: Text(
                            'No maps or drawings yet — nothing stored.')),
                  ),
                if (_dxfUsage.isNotEmpty) ...[
                  const SizedBox(height: 8),
                  Text(
                    'DXF DRAWINGS',
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                          letterSpacing: 1.2,
                          fontWeight: FontWeight.w800,
                        ),
                  ),
                  const SizedBox(height: 8),
                  for (final u in _dxfUsage)
                    Card(
                      child: ListTile(
                        leading: const Icon(Icons.polyline,
                            color: PatokTheme.accent),
                        title: Text(u.drawing.name,
                            maxLines: 1, overflow: TextOverflow.ellipsis),
                        subtitle: Text(
                            'Drawing file ${formatBytes(u.dxfBytes)} · Geometry cache ${formatBytes(u.cacheBytes)}'),
                        trailing: Text(
                          formatBytes(u.total),
                          style: const TextStyle(fontWeight: FontWeight.w600),
                        ),
                      ),
                    ),
                ],
              ],
            ),
    );
  }
}

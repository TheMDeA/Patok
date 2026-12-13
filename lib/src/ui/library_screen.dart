import 'dart:io';

import 'package:material_ui/material_ui.dart';

import '../dxf/dxf_crs.dart';
import '../dxf/dxf_import.dart';
import '../formatters.dart';
import '../models.dart';
import '../services.dart';
import '../theme.dart';
import 'app_scope.dart';
import 'dxf_import_screen.dart';
import 'import_screen.dart';
import 'map_info_sheet.dart';

/// Moves each existing file in [paths] to `<path>.undo` and returns the
/// backup files created (empty when none of the files existed). Returns
/// null if any move failed — files already moved are put back first, so
/// the caller can abort a delete without losing data.
Future<List<File>?> moveAsideForUndo(List<String> paths) async {
  final moved = <File>[];
  for (final p in paths) {
    final f = File(p);
    if (!await f.exists()) continue;
    final backup = File('$p.undo');
    try {
      await f.rename(backup.path);
      moved.add(backup);
    } catch (_) {
      // Put back what was already moved, then report the failure.
      for (final b in moved) {
        try {
          await b.rename(b.path.replaceAll(RegExp(r'\.undo$'), ''));
        } catch (_) {}
      }
      return null;
    }
  }
  return moved;
}

/// Moves each `<path>.undo` backup back to its original path. Returns
/// false if any restore failed; files that did move back stay moved,
/// the rest are left at their `.undo` path for manual recovery.
Future<bool> restoreFromUndo(List<File> backups) async {
  var ok = true;
  for (final backup in backups) {
    try {
      final orig = backup.path.replaceAll(RegExp(r'\.undo$'), '');
      await backup.rename(orig);
    } catch (_) {
      ok = false;
    }
  }
  return ok;
}

/// Map library: search, PDF/DXF import card, lazy sliver library cards, and filters.
class LibraryScreen extends StatefulWidget {
  const LibraryScreen({
    super.key,
    required this.onOpenMap,
    required this.onOpenDxf,
    required this.onPickPointOnMap,
  });

  final void Function(GeoMap) onOpenMap;
  final void Function(DxfImport) onOpenDxf;
  final Future<({double lon, double lat})?> Function(String prompt)
      onPickPointOnMap;

  @override
  State<LibraryScreen> createState() => _LibraryScreenState();
}

enum _Filter { recent, name, favorites }

class _LibraryScreenState extends State<LibraryScreen> {
  String _query = '';
  _Filter _filter = _Filter.recent;

  late final MapLibrary _library;
  final Map<String, String> _sizes = {};

  /// Last deleted map + its PDF moved aside, for snackbar undo.
  GeoMap? _lastDeletedMap;
  File? _lastDeletedBackup;

  /// Last deleted DXF import + its files moved aside, for snackbar undo.
  DxfImport? _lastDeletedDxf;
  final List<File> _lastDeletedDxfBackups = [];

  @override
  void initState() {
    super.initState();
    _library = AppScope.of(context).library..addListener(_onLibraryChanged);
    _refreshSizes();
  }

  @override
  void dispose() {
    _library.removeListener(_onLibraryChanged);
    final b = _lastDeletedBackup;
    if (b != null) {
      try {
        if (b.existsSync()) b.deleteSync();
      } catch (_) {}
    }
    for (final f in _lastDeletedDxfBackups) {
      try {
        if (f.existsSync()) f.deleteSync();
      } catch (_) {}
    }
    super.dispose();
  }

  void _onLibraryChanged() {
    if (!mounted) return;
    _refreshSizes();
    setState(() {});
  }

  Future<void> _refreshSizes() async {
    final lib = AppScope.of(context).library;
    final sizes = <String, String>{};
    for (final m in lib.maps) {
      sizes[m.id] = formatBytes(await _sizeOf(File(lib.pdfPath(m))));
    }
    for (final d in lib.dxfImports) {
      sizes[d.id] = formatBytes(await _sizeOf(File(lib.dxfPath(d))));
    }
    if (!mounted) return;
    setState(() {
      _sizes
        ..clear()
        ..addAll(sizes);
    });
  }

  Future<int> _sizeOf(File f) async {
    try {
      return await f.exists() ? await f.length() : 0;
    } catch (_) {
      return 0;
    }
  }

  List<GeoMap> get _visibleMaps {
    final maps = AppScope.of(context).library.maps;
    var list = maps.where((m) {
      if (_query.isEmpty) return true;
      return m.name.toLowerCase().contains(_query.toLowerCase());
    }).toList();
    switch (_filter) {
      case _Filter.recent:
        list.sort((a, b) => b.addedAt.compareTo(a.addedAt));
        break;
      case _Filter.name:
        list.sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
        break;
      case _Filter.favorites:
        list = list.where((m) => m.isFavorite).toList();
        list.sort((a, b) => b.addedAt.compareTo(a.addedAt));
        break;
    }
    return list;
  }

  Future<void> _import() async {
    final result = await Navigator.push<GeoMap>(
      context,
      MaterialPageRoute(builder: (_) => const ImportScreen()),
    );
    if (result != null && mounted) {
      _refreshSizes();
      setState(() {});
      widget.onOpenMap(result);
    } else if (mounted) {
      setState(() {});
    }
  }

  List<DxfImport> get _visibleDxfs {
    final dxfs = AppScope.of(context).library.dxfImports;
    final list = dxfs.where((d) {
      if (_query.isEmpty) return true;
      return d.name.toLowerCase().contains(_query.toLowerCase());
    }).toList();
    if (_filter == _Filter.name) {
      list.sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
    } else {
      list.sort((a, b) => b.addedAt.compareTo(a.addedAt));
    }
    return list;
  }

  Future<void> _importDxf() async {
    final flow = DxfImportFlow();
    while (mounted) {
      final result = await Navigator.push<dynamic>(
        context,
        MaterialPageRoute(builder: (_) => DxfImportScreen(flow: flow)),
      );
      if (result is DxfImport) {
        _refreshSizes();
        setState(() {});
        widget.onOpenDxf(result);
        return;
      }
      if (result is DxfPickRequested) {
        final pt = await widget.onPickPointOnMap(result.prompt);
        if (pt != null) {
          flow.setRealPosition(result.pointIndex, pt.lon, pt.lat);
        }
        continue;
      }
      if (mounted) setState(() {});
      return;
    }
  }

  Future<void> _addDxfToOverlay(DxfImport d) async {
    if (d.visible) return;
    final scope = AppScope.of(context);
    final messenger = ScaffoldMessenger.of(context);
    setState(() => d.visible = true);
    await scope.library.save();
    messenger.showSnackBar(
      SnackBar(content: Text('"${d.name}" added to overlay')),
    );
  }

  Future<void> _deleteDxf(DxfImport d) async {
    final scope = AppScope.of(context);
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Delete drawing?'),
        content: Text(
            '"${d.name}" and its ${d.cadLayers.length} CAD layer(s) will be removed.'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('Cancel')),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('Delete')),
        ],
      ),
    );
    if (ok == true) {
      for (final b in _lastDeletedDxfBackups) {
        try {
          await b.delete();
        } catch (_) {}
      }
      _lastDeletedDxf = null;
      _lastDeletedDxfBackups.clear();
      final moved = await moveAsideForUndo(
          [scope.library.dxfPath(d), scope.library.dxfCachePath(d)]);
      if (moved == null) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
                content: Text(
                    'Couldn\'t delete "${d.name}" — please try again')),
          );
        }
        return;
      }
      try {
        await scope.library.removeDxf(d);
      } catch (_) {
        await restoreFromUndo(moved);
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
                content: Text(
                    'Couldn\'t delete "${d.name}" — please try again')),
          );
        }
        return;
      }
      _lastDeletedDxfBackups.addAll(moved);
      if (moved.isNotEmpty) _lastDeletedDxf = d;
      _sizes.remove(d.id);
      if (mounted) {
        setState(() {});
        final ctrl = ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('"${d.name}" deleted'),
            action: SnackBarAction(label: 'Undo', onPressed: _undoDeleteDxf),
          ),
        );
        ctrl.closed.then((_) async {
          if (_lastDeletedDxf?.id == d.id) {
            final stale = List<File>.from(_lastDeletedDxfBackups);
            _lastDeletedDxf = null;
            _lastDeletedDxfBackups.clear();
            for (final f in stale) {
              try {
                if (await f.exists()) await f.delete();
              } catch (_) {}
            }
          }
        });
      }
    }
  }

  Future<void> _undoDeleteDxf() async {
    final d = _lastDeletedDxf;
    final backups = List<File>.from(_lastDeletedDxfBackups);
    _lastDeletedDxf = null;
    _lastDeletedDxfBackups.clear();
    if (!mounted) return;
    if (d == null || backups.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
            content: Text(
                'Couldn\'t restore the drawing — the files are gone')),
      );
      return;
    }
    final scope = AppScope.of(context);
    final messenger = ScaffoldMessenger.of(context);
    if (!await restoreFromUndo(backups)) {
      messenger.showSnackBar(
        SnackBar(content: Text('Couldn\'t restore "${d.name}"')),
      );
      return;
    }
    if (!scope.library.dxfImports.any((x) => x.id == d.id)) {
      scope.library.dxfImports.add(d);
    }
    await scope.library.save();
    _refreshSizes();
    if (mounted) setState(() {});
  }

  Future<void> _toggleFavorite(GeoMap m) async {
    final scope = AppScope.of(context);
    setState(() => m.isFavorite = !m.isFavorite);
    await scope.library.save();
  }

  Future<void> _addToOverlay(GeoMap m) async {
    if (m.visible) return;
    final scope = AppScope.of(context);
    final messenger = ScaffoldMessenger.of(context);
    setState(() => m.visible = true);
    await scope.library.save();
    messenger.showSnackBar(
      SnackBar(content: Text('"${m.name}" added to overlay')),
    );
  }

  Future<void> _delete(GeoMap m) async {
    final scope = AppScope.of(context);
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Delete map?'),
        content: Text(
            '"${m.name}" and its ${m.pages.length} georeferenced page(s) will be removed.'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('Cancel')),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('Delete')),
        ],
      ),
    );
    if (ok == true) {
      final oldBackup = _lastDeletedBackup;
      _lastDeletedMap = null;
      _lastDeletedBackup = null;
      if (oldBackup != null) {
        try {
          if (await oldBackup.exists()) await oldBackup.delete();
        } catch (_) {}
      }
      final moved = await moveAsideForUndo([scope.library.pdfPath(m)]);
      if (moved == null) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
                content: Text(
                    'Couldn\'t delete "${m.name}" — please try again')),
          );
        }
        return;
      }
      try {
        await scope.library.remove(m);
      } catch (_) {
        await restoreFromUndo(moved);
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
                content: Text(
                    'Couldn\'t delete "${m.name}" — please try again')),
          );
        }
        return;
      }
      await scope.renderService.evict(scope.library.pdfPath(m));
      await scope.thumbnailService.deleteThumbnail(m.id);
      if (moved.isNotEmpty) {
        _lastDeletedMap = m;
        _lastDeletedBackup = moved.single;
      }
      _sizes.remove(m.id);
      if (mounted) {
        setState(() {});
        final ctrl = ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('"${m.name}" deleted'),
            action: SnackBarAction(label: 'Undo', onPressed: _undoDelete),
          ),
        );
        final backup = _lastDeletedBackup;
        ctrl.closed.then((_) async {
          if (_lastDeletedMap?.id == m.id && backup != null) {
            _lastDeletedMap = null;
            _lastDeletedBackup = null;
            try {
              if (await backup.exists()) await backup.delete();
            } catch (_) {}
          }
        });
      }
    }
  }

  Future<void> _undoDelete() async {
    final m = _lastDeletedMap;
    final backup = _lastDeletedBackup;
    _lastDeletedMap = null;
    _lastDeletedBackup = null;
    if (!mounted) return;
    if (m == null || backup == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
            content: Text('Couldn\'t restore the map — the file is gone')),
      );
      return;
    }
    final scope = AppScope.of(context);
    final messenger = ScaffoldMessenger.of(context);
    if (!await restoreFromUndo([backup])) {
      messenger.showSnackBar(
        SnackBar(content: Text('Couldn\'t restore "${m.name}"')),
      );
      return;
    }
    if (!scope.library.maps.any((x) => x.id == m.id)) {
      scope.library.maps.add(m);
    }
    await scope.library.save();
    _refreshSizes();
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final maps = _visibleMaps;
    final dxfs = _visibleDxfs;
    return Scaffold(
      appBar: AppBar(
        title: const Text('Map library'),
        actions: [
          IconButton(
            icon: const Icon(Icons.file_download_outlined),
            tooltip: 'Import map',
            onPressed: _import,
          ),
        ],
      ),
      body: CustomScrollView(
        slivers: [
          SliverPadding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 10),
            sliver: SliverToBoxAdapter(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  TextField(
                    decoration: InputDecoration(
                      hintText: 'Search your maps',
                      prefixIcon: const Icon(Icons.search),
                      filled: true,
                      fillColor: PatokTheme.surface,
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(13),
                        borderSide: BorderSide.none,
                      ),
                      contentPadding:
                          const EdgeInsets.symmetric(vertical: 12),
                    ),
                    onChanged: (v) => setState(() => _query = v),
                  ),
                  const SizedBox(height: 16),
                  Container(
                    padding: const EdgeInsets.all(18),
                    decoration: const BoxDecoration(
                      color: PatokTheme.accent,
                      borderRadius: BorderRadius.only(
                        topLeft: Radius.circular(20),
                        topRight: Radius.circular(20),
                        bottomLeft: Radius.circular(20),
                        bottomRight: Radius.circular(6),
                      ),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Text(
                          'Bring your own map',
                          style: TextStyle(
                            fontSize: 17,
                            fontWeight: FontWeight.w700,
                            color: Colors.black,
                          ),
                        ),
                        const SizedBox(height: 6),
                        Text(
                          'Select a georeferenced PDF or DXF from device storage. '
                          'Processing stays on-device and visible.',
                          style: TextStyle(
                            fontSize: 12,
                            color: Colors.black.withValues(alpha: 0.75),
                          ),
                        ),
                        const SizedBox(height: 12),
                        Row(
                          children: [
                            FilledButton(
                              style: FilledButton.styleFrom(
                                backgroundColor: Colors.black,
                                foregroundColor: Colors.white,
                              ),
                              onPressed: _import,
                              child: const Text('Import PDF'),
                            ),
                            const SizedBox(width: 8),
                            FilledButton(
                              style: FilledButton.styleFrom(
                                backgroundColor: Colors.black,
                                foregroundColor: Colors.white,
                              ),
                              onPressed: _importDxf,
                              child: const Text('Import DXF'),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 20),
                  Text(
                    'YOUR LIBRARY',
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                          letterSpacing: 1.2,
                          fontWeight: FontWeight.w800,
                        ),
                  ),
                  if (maps.isEmpty) ...[
                    const SizedBox(height: 10),
                    Container(
                      padding: const EdgeInsets.all(18),
                      decoration: BoxDecoration(
                        border: Border.all(
                          color:
                              PatokTheme.onSurfaceDim.withValues(alpha: 0.4),
                        ),
                        borderRadius: BorderRadius.circular(15),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            _filter == _Filter.favorites
                                ? 'No favorites yet'
                                : 'No maps yet',
                            style: Theme.of(context).textTheme.titleMedium,
                          ),
                          const SizedBox(height: 4),
                          Text(
                            _filter == _Filter.favorites
                                ? 'Star a map to pin it here.'
                                : 'Imported sheets will be grouped here and available offline.',
                            style: Theme.of(context).textTheme.bodySmall,
                          ),
                        ],
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
          if (maps.isNotEmpty)
            SliverPadding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              sliver: SliverList.builder(
                itemCount: maps.length,
                itemBuilder: (context, i) {
                  final m = maps[i];
                  return Padding(
                    padding: const EdgeInsets.only(bottom: 10),
                    child: _MapCard(
                      map: m,
                      sizeLabel: _sizes[m.id],
                      onOpen: () => widget.onOpenMap(m),
                      onToggleFavorite: () => _toggleFavorite(m),
                      onDelete: () => _delete(m),
                      onShowInfo: () => showMapInfoSheet(context, m),
                      onAddToOverlay:
                          m.visible ? null : () => _addToOverlay(m),
                    ),
                  );
                },
              ),
            ),
          SliverPadding(
            padding: const EdgeInsets.fromLTRB(16, 16, 16, 10),
            sliver: SliverToBoxAdapter(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'QUICK FILTERS',
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                          letterSpacing: 1.2,
                          fontWeight: FontWeight.w800,
                        ),
                  ),
                  const SizedBox(height: 10),
                  Row(
                    children: [
                      _FilterChip(
                        label: 'Recent',
                        selected: _filter == _Filter.recent,
                        onSelected: () =>
                            setState(() => _filter = _Filter.recent),
                      ),
                      const SizedBox(width: 8),
                      _FilterChip(
                        label: 'Name (A–Z)',
                        selected: _filter == _Filter.name,
                        onSelected: () =>
                            setState(() => _filter = _Filter.name),
                      ),
                      const SizedBox(width: 8),
                      _FilterChip(
                        label: 'Favorites',
                        selected: _filter == _Filter.favorites,
                        onSelected: () =>
                            setState(() => _filter = _Filter.favorites),
                      ),
                    ],
                  ),
                  const SizedBox(height: 20),
                  Text(
                    'DXF DRAWINGS',
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                          letterSpacing: 1.2,
                          fontWeight: FontWeight.w800,
                        ),
                  ),
                  if (dxfs.isEmpty) ...[
                    const SizedBox(height: 10),
                    Container(
                      padding: const EdgeInsets.all(18),
                      decoration: BoxDecoration(
                        border: Border.all(
                          color:
                              PatokTheme.onSurfaceDim.withValues(alpha: 0.4),
                        ),
                        borderRadius: BorderRadius.circular(15),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            'No DXF drawings yet',
                            style: Theme.of(context).textTheme.titleMedium,
                          ),
                          const SizedBox(height: 4),
                          Text(
                            'Import a mine plan DXF (UTM or local grid) to overlay its linework.',
                            style: Theme.of(context).textTheme.bodySmall,
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 86),
                  ],
                ],
              ),
            ),
          ),
          if (dxfs.isNotEmpty)
            SliverPadding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 96),
              sliver: SliverList.builder(
                itemCount: dxfs.length,
                itemBuilder: (context, i) {
                  final d = dxfs[i];
                  return Padding(
                    padding: const EdgeInsets.only(bottom: 10),
                    child: _DxfCard(
                      drawing: d,
                      sizeLabel: _sizes[d.id],
                      onOpen: () => widget.onOpenDxf(d),
                      onDelete: () => _deleteDxf(d),
                      onAddToOverlay:
                          d.visible ? null : () => _addDxfToOverlay(d),
                    ),
                  );
                },
              ),
            ),
        ],
      ),
    );
  }
}

class _FilterChip extends StatelessWidget {
  const _FilterChip({
    required this.label,
    required this.selected,
    required this.onSelected,
  });
  final String label;
  final bool selected;
  final VoidCallback onSelected;

  @override
  Widget build(BuildContext context) {
    return Expanded(
      child: ChoiceChip(
        label: Text(label),
        selected: selected,
        onSelected: (_) => onSelected(),
      ),
    );
  }
}

class _Thumbnail extends StatefulWidget {
  const _Thumbnail({required this.map});
  final GeoMap map;

  @override
  State<_Thumbnail> createState() => _ThumbnailState();
}

class _ThumbnailState extends State<_Thumbnail> {
  late Future<File?> _future;

  @override
  void initState() {
    super.initState();
    _future = AppScope.of(context).thumbnailService.ensureThumbnail(
      widget.map,
    );
  }

  @override
  void didUpdateWidget(covariant _Thumbnail oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.map.id != widget.map.id) {
      _future = AppScope.of(context).thumbnailService.ensureThumbnail(
        widget.map,
      );
    }
  }

  Widget _placeholder() => Container(
        width: 64,
        height: 64,
        decoration: BoxDecoration(
          color: PatokTheme.accent.withValues(alpha: 0.15),
          borderRadius: BorderRadius.circular(12),
        ),
        child: const Icon(Icons.map, color: PatokTheme.accent),
      );

  @override
  Widget build(BuildContext context) {
    return FutureBuilder<File?>(
      future: _future,
      builder: (context, snap) {
        final file = snap.data;
        if (file == null) return _placeholder();
        return ClipRRect(
          borderRadius: BorderRadius.circular(12),
          child: Image.file(
            file,
            width: 64,
            height: 64,
            fit: BoxFit.cover,
            errorBuilder: (_, _, _) => _placeholder(),
          ),
        );
      },
    );
  }
}

class _MapCard extends StatelessWidget {
  const _MapCard({
    required this.map,
    required this.sizeLabel,
    required this.onOpen,
    required this.onToggleFavorite,
    required this.onDelete,
    required this.onShowInfo,
    required this.onAddToOverlay,
  });
  final GeoMap map;
  final String? sizeLabel;
  final VoidCallback? onAddToOverlay;
  final VoidCallback onOpen;
  final VoidCallback onToggleFavorite;
  final VoidCallback onDelete;
  final VoidCallback onShowInfo;

  @override
  Widget build(BuildContext context) {
    return Card(
      child: InkWell(
        borderRadius: BorderRadius.circular(16),
        onTap: onOpen,
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Row(
            children: [
              _Thumbnail(map: map),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(map.name,
                        style: Theme.of(context).textTheme.titleMedium),
                    const SizedBox(height: 4),
                    Text(
                      sizeLabel != null
                          ? '$sizeLabel • ${map.pages.length} georeferenced page(s)'
                          : '${map.pages.length} georeferenced page(s)',
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                    if (map.pages.isNotEmpty &&
                        map.pages.first.georef.crsDescription != null)
                      Text(
                        map.pages.first.georef.crsDescription!,
                        style: Theme.of(context).textTheme.bodySmall,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                  ],
                ),
              ),
              IconButton(
                icon: Icon(
                  map.isFavorite ? Icons.star : Icons.star_outline,
                  color: map.isFavorite ? PatokTheme.accent : null,
                ),
                tooltip: 'Favorite',
                onPressed: onToggleFavorite,
              ),
              PopupMenuButton<String>(
                tooltip: 'More options',
                onSelected: (v) {
                  switch (v) {
                    case 'info':
                      onShowInfo();
                    case 'overlay':
                      onAddToOverlay?.call();
                    case 'delete':
                      onDelete();
                  }
                },
                itemBuilder: (_) => [
                  const PopupMenuItem(
                    value: 'info',
                    child: ListTile(
                      dense: true,
                      leading: Icon(Icons.info_outline),
                      title: Text('Map info'),
                    ),
                  ),
                  if (onAddToOverlay != null)
                    const PopupMenuItem(
                      value: 'overlay',
                      child: ListTile(
                        dense: true,
                        leading: Icon(Icons.layers_outlined),
                        title: Text('Add to overlay'),
                      ),
                    ),
                  const PopupMenuItem(
                    value: 'delete',
                    child: ListTile(
                      dense: true,
                      leading: Icon(Icons.delete_outline),
                      title: Text('Delete'),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Library card for an imported DXF drawing.
class _DxfCard extends StatelessWidget {
  const _DxfCard({
    required this.drawing,
    required this.sizeLabel,
    required this.onOpen,
    required this.onDelete,
    required this.onAddToOverlay,
  });
  final DxfImport drawing;
  final String? sizeLabel;
  final VoidCallback onOpen;
  final VoidCallback onDelete;
  final VoidCallback? onAddToOverlay;

  String _crsLabel() => switch (drawing.crs) {
        DxfUtm(:var zone, :var southernHemisphere) =>
          'UTM $zone${southernHemisphere ? 'S' : 'N'}',
        DxfLocalGrid(:var name) => name,
      };

  @override
  Widget build(BuildContext context) {
    return Card(
      child: InkWell(
        borderRadius: BorderRadius.circular(16),
        onTap: onOpen,
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Row(
            children: [
              Container(
                width: 64,
                height: 64,
                decoration: BoxDecoration(
                  color: PatokTheme.accent.withValues(alpha: 0.15),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: const Icon(Icons.polyline, color: PatokTheme.accent),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(drawing.name,
                        style: Theme.of(context).textTheme.titleMedium),
                    const SizedBox(height: 4),
                    Text(
                      [
                        if (sizeLabel case final sl) sl,
                        '${drawing.cadLayers.length} CAD layer(s)',
                        _crsLabel(),
                      ].join(' • '),
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                  ],
                ),
              ),
              PopupMenuButton<String>(
                tooltip: 'More options',
                onSelected: (v) {
                  switch (v) {
                    case 'overlay':
                      onAddToOverlay?.call();
                    case 'delete':
                      onDelete();
                  }
                },
                itemBuilder: (_) => [
                  if (onAddToOverlay != null)
                    const PopupMenuItem(
                      value: 'overlay',
                      child: ListTile(
                        dense: true,
                        leading: Icon(Icons.layers_outlined),
                        title: Text('Add to overlay'),
                      ),
                    ),
                  const PopupMenuItem(
                    value: 'delete',
                    child: ListTile(
                      dense: true,
                      leading: Icon(Icons.delete_outline),
                      title: Text('Delete'),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

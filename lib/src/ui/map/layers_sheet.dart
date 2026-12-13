import 'package:material_ui/material_ui.dart';

import '../../dxf/dxf_import.dart';
import '../../formatters.dart';
import '../../models.dart';
import '../../theme.dart';

/// Modal bottom sheet to toggle UTM grid, PDF map overlays, and DXF layers.
class LayersSheet extends StatefulWidget {
  const LayersSheet({
    super.key,
    required this.maps,
    required this.dxfs,
    required this.showGrid,
    required this.onStateChanged,
    required this.onGridChanged,
    required this.onZoom,
    required this.onDxfChanged,
    required this.onDxfCadLayer,
    required this.onDxfZoom,
  });

  final List<GeoMap> maps;
  final List<DxfImport> dxfs;
  final bool showGrid;
  final Future<void> Function(GeoMap) onStateChanged;
  final Future<void> Function(bool) onGridChanged;
  final void Function(GeoMap) onZoom;
  final Future<void> Function(DxfImport) onDxfChanged;
  final Future<void> Function(DxfImport, String, bool) onDxfCadLayer;
  final void Function(DxfImport) onDxfZoom;

  @override
  State<LayersSheet> createState() => _LayersSheetState();
}

class _LayersSheetState extends State<LayersSheet> {
  late bool _showGrid;

  @override
  void initState() {
    super.initState();
    _showGrid = widget.showGrid;
  }

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('Layers', style: Theme.of(context).textTheme.headlineSmall),
            const SizedBox(height: 8),
            Card(
              child: SwitchListTile(
                title: const Text('UTM grid'),
                subtitle: const Text('Coordinate grid over the map'),
                value: _showGrid,
                onChanged: (v) async {
                  setState(() => _showGrid = v);
                  await widget.onGridChanged(v);
                },
              ),
            ),
            const SizedBox(height: 8),
            if (widget.maps.isEmpty && widget.dxfs.isEmpty)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 24),
                child: Center(
                  child: Text(
                    'No maps yet.\nImport a georeferenced PDF or DXF to begin.',
                    textAlign: TextAlign.center,
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                ),
              ),
            if (widget.maps.isNotEmpty)
              Flexible(
                child: ListView.builder(
                  shrinkWrap: true,
                  itemCount: widget.maps.length,
                  itemBuilder: (_, i) {
                    final m = widget.maps[i];
                    return Card(
                      child: Padding(
                        padding: const EdgeInsets.all(12),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        m.name,
                                        style: Theme.of(context)
                                            .textTheme
                                            .titleMedium,
                                      ),
                                      Text(
                                        '${m.pages.length} page(s) georeferenced',
                                        style: Theme.of(context)
                                            .textTheme
                                            .bodySmall,
                                      ),
                                    ],
                                  ),
                                ),
                                IconButton(
                                  icon: const Icon(Icons.center_focus_strong),
                                  tooltip: 'Zoom to map',
                                  onPressed: () => widget.onZoom(m),
                                ),
                                Switch(
                                  value: m.visible,
                                  onChanged: (v) async {
                                    setState(() => m.visible = v);
                                    await widget.onStateChanged(m);
                                  },
                                ),
                              ],
                            ),
                            Row(
                              children: [
                                const Icon(
                                  Icons.opacity,
                                  size: 18,
                                  color: PatokTheme.onSurfaceDim,
                                ),
                                Expanded(
                                  child: Slider(
                                    value: m.opacity,
                                    onChanged: (v) =>
                                        setState(() => m.opacity = v),
                                    onChangeEnd: (_) =>
                                        widget.onStateChanged(m),
                                  ),
                                ),
                                SizedBox(
                                  width: 48,
                                  child: Text(
                                    '${(m.opacity * 100).round()}%',
                                    style: Theme.of(context)
                                        .textTheme
                                        .bodySmall,
                                  ),
                                ),
                              ],
                            ),
                          ],
                        ),
                      ),
                    );
                  },
                ),
              ),
            if (widget.dxfs.isNotEmpty) ...[
              const SizedBox(height: 12),
              Text(
                'DXF overlays',
                style: Theme.of(context).textTheme.titleMedium,
              ),
              const SizedBox(height: 8),
              Flexible(
                child: ListView.builder(
                  shrinkWrap: true,
                  itemCount: widget.dxfs.length,
                  itemBuilder: (_, i) {
                    final d = widget.dxfs[i];
                    final layers = d.cadLayers.keys.toList()..sort();
                    return Card(
                      child: ExpansionTile(
                        leading: const Icon(Icons.polyline),
                        title: Text(d.name),
                        subtitle: Text(
                          '${layers.length} CAD layer(s) • ${formatDxfCrs(d.crs)}',
                        ),
                        trailing: Switch(
                          value: d.visible,
                          onChanged: (v) async {
                            setState(() => d.visible = v);
                            await widget.onDxfChanged(d);
                          },
                        ),
                        children: [
                          Row(
                            children: [
                              IconButton(
                                icon: const Icon(Icons.center_focus_strong),
                                tooltip: 'Zoom to drawing',
                                onPressed: () => widget.onDxfZoom(d),
                              ),
                              const Icon(
                                Icons.opacity,
                                size: 18,
                                color: PatokTheme.onSurfaceDim,
                              ),
                              Expanded(
                                child: Slider(
                                  value: d.opacity,
                                  onChanged: (v) =>
                                      setState(() => d.opacity = v),
                                  onChangeEnd: (_) => widget.onDxfChanged(d),
                                ),
                              ),
                              SizedBox(
                                width: 48,
                                child: Text(
                                  '${(d.opacity * 100).round()}%',
                                  style: Theme.of(context).textTheme.bodySmall,
                                ),
                              ),
                            ],
                          ),
                          for (final layer in layers)
                            SwitchListTile(
                              dense: true,
                              title: Text(
                                layer,
                                style: Theme.of(context).textTheme.bodyMedium,
                              ),
                              value: d.cadLayers[layer] ?? true,
                              onChanged: (v) async {
                                setState(() => d.cadLayers[layer] = v);
                                await widget.onDxfCadLayer(d, layer, v);
                              },
                            ),
                        ],
                      ),
                    );
                  },
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

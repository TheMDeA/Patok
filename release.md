# Patok v1.2.1

Fixes DXF drawings not appearing on the map when opened, with offline bundled
glyphs, isolated geometry/label sources, and faster vector layer styling.

## What's fixed
- **DXF overlays now render reliably offline**: bundled `NotoSansRegular` SDF
  glyphs in the APK assets, configured local `"glyphs"` in the map style,
  separated DXF vector geometry (`fill`, `line`, `point`) from text labels onto
  independent GeoJSON sources so label glyphs never drop vector tiles, and
  sanitized unsupported characters in labels
- **Faster vector rendering**: switched DXF fills, lines, and points to
  data-driven per-feature color expressions instead of spawning separate layers
  per CAD color
- **Race, permission & zoom fixes**: eliminated a style-reload vs. `openDxf`
  race condition, gated `myLocationRenderMode` on location permission,
  validated projected WGS84 coordinates, and hardened DXF zoom for
  single-point, 1D-line, and follow-me states

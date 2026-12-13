# Patok v1.2.0

Hardened GeoPDF/DXF parsing, crash-safe track checkpointing, GPX/GeoJSON field
export, and UI/Android reliability updates.

## What's new
- Export saved waypoints, measurements, and tracks as GPX or GeoJSON from the
  Field screen (copied to clipboard)
- Crash-safe track checkpointing with a partial-track recovery card on the
  Field screen if recording is interrupted
- "Open with Patok" share and view intent support for `.dxf` drawings alongside
  `.pdf` maps
- Hardened GeoPDF support: rejects encrypted PDFs cleanly, guards `/Prev` xref
  cycles, supports hybrid `/XRefStm`, inherits parent `/MediaBox`/`/CropBox`/
  `/Rotate`, shifts `/CropBox` origins, and supports rotated `/CTM`, nested
  `/Registration`, and `/ProjectionType /UT`
- Hardened DXF parsing & rendering: clear error for Binary DXF, filters Paper
  Space and polyface face records, respects frozen layers, fixes `TEXT`/`MTEXT`
  alignment/cleanup/rotation, fixes `HATCH` bulges/CW edge-arcs/holes, closes
  `SPLINE`s, case-insensitive block/layer lookup, and full 256-color ACI palette
- Smoother map state and UI: serialized overlays and DXF layer z-ordering,
  rotated scale-bar math, map-ready jump gating, immediate stalled-download
  cancellation, and hardened Android track service/GNSS lifecycle

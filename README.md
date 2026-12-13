# Patok

Offline georeferenced map and CAD reader for Android — import a
georeferenced PDF or AutoCAD DXF drawing, see it on the map with your GPS
position, record tracks, measure distances/areas, and drop waypoints.

> *Patok* — the survey stake hammered into the ground. Every surveyor knows it.

## Stack

| Piece | Package | Notes |
|---|---|---|
| Map | `maplibre_gl` 0.27.1 | BSD, offline-first, image & GeoJSON layers |
| PDF rendering | `pdfrx` 2.6.5 (PDFium) | MIT, page & region -> PNG at any DPI |
| Reprojection | `proj4dart` 3.0.0 | MIT, OGC/ESRI WKT + proj strings |
| GeoPDF parser | `lib/src/geopdf/` | Hand-written, zero GPL dependency |
| DXF parser | `lib/src/dxf/` | Streaming ASCII DXF -> WGS84 GeoJSON chunks |
| GPS | `geolocator` | Works fully offline (plus native Android GNSS) |
| File picking | `file_picker` | System picker + Android Open-with share intents |

All licenses are permissive (MIT/BSD/Apache-2.0).

## What the parsers read

### GeoPDF (`lib/src/geopdf/`)
Minimal lazy PDF parser (classic xref tables, xref streams, hybrid `/XRefStm`,
object streams, FlateDecode with PNG/TIFF predictors) plus a georeferencing
extractor supporting both real-world encodings:

- **OGC/Adobe style** — page `/VP` viewport -> `/Measure /Subtype /GEO`
  (`/GPTS` lon/lat + `/LPTS` page coords, affine least-squares fit, `/CropBox` origin shift)
- **TerraGo style** — page `/LGIDict` with `/CTM` or `/Registration` +
  `/Projection` (`/WKT` or synthesized `/ProjectionType` `/UT`/`/GE`)

### AutoCAD DXF (`lib/src/dxf/`)
Streaming 64 KB ASCII DXF reader with model-space filtering, frozen/off layer
handling, block `INSERT` expansion (including affine rotation/scale/shear),
256-color ACI palette lookup, and projection into WGS84 via either:

- **UTM** (zone 1–60 N/S)
- **Saved local mine grids** (two-point similarity solve persisted locally)

## Project layout

```
lib/
  main.dart                     App entry + singletons via AppScope
  src/
    formatters.dart             Coordinate/unit formatters, name dialog, GPX/GeoJSON export
    models.dart                 GeoMap, PageGeoref, Waypoint, Measurement
    refresh_guard.dart          Coalescing RefreshGuard + FIFO SerialQueue
    services.dart               MapLibrary, ImportService, RenderService,
                                ThumbnailService, LocationService, TrackRecorder,
                                GnssService, SettingsService, FieldDataStore
    share_intent_service.dart   Android Open-with PDF/DXF intent stream
    theme.dart                  Field-dark & sunlight themes, orange accent
    update_service.dart         GitHub release checker + resumable APK updater
    waypoint_averaging.dart     Incremental tangent-plane GPS averaging
    dxf/
      dxf_crs.dart              UTM & similarity local-grid CRS + store
      dxf_import.dart           Projection to chunked GeoJSON + atomic cache
      dxf_model.dart            2D entities, transforms, 256-color ACI palette
      dxf_parser.dart           Streaming ASCII DXF parser
    geopdf/
      georef.dart               OGC & TerraGo extractor, affine math, UTM
      pdf_model.dart            PDF object model
      pdf_parser.dart           xref/stream parser
    ui/
      app_scope.dart            InheritedWidget app service container
      home_screen.dart          Bottom-nav shell + share/crash-recovery wiring
      library_screen.dart       Sliver library, search/filters, Undo delete
      import_screen.dart        PDF import progress & summary
      dxf_import_screen.dart    DXF summary, UTM/local-grid wizard, pick loop
      field_screen.dart         GPS/track tools, partial-track card, GPX/GeoJSON copy
      map_screen.dart           MapLibre workspace & high-detail zoom overlays
      map/
        dxf_chunk.dart          Chunked DXF style state & height buckets
        layers_sheet.dart       UTM grid, PDF opacity/visibility, DXF CAD toggles
        map_widgets.dart        GpsBar, ScaleBar, MeasurePanel, Crosshair, RecPill
        utm_grid.dart           Viewport UTM graticule generator
        waypoint_sheet.dart     Tapped waypoint actions
      map_info_sheet.dart       Per-page GeoPDF metadata sheet
      average_waypoint_sheet.dart
      settings_screen.dart      Coordinate format, DPI, detail zoom, sunlight, updates
      storage_screen.dart       Disk usage breakdown & cache cleanup
      update_sheet.dart         Release notes + resumable download & install sheet
assets/
  map_style.json                Minimal offline dark style (v8)
```

## Rendering pipeline

1. Pick or share a PDF -> copied to app storage (`maps/<id>.pdf`), parsed in an isolate.
2. Page corners are computed in WGS84 and stored; visible pages render via PDFium up to a **2048 px** long-edge cap for device memory safety (plus viewport-cropped high-detail overlays when zoomed in past base resolution).
3. DXF drawings project off the UI thread into size-bounded GeoJSON chunks cached in `dxf/<id>.json` and render above PDF layers and below field annotations.

## Android notes

- Android-only (`--platforms=android`); `applicationId com.dmda.patok`
- Permissions: `ACCESS_FINE_LOCATION`, `ACCESS_COARSE_LOCATION`,
  `FOREGROUND_SERVICE`, `FOREGROUND_SERVICE_LOCATION`, `POST_NOTIFICATIONS`,
  `INTERNET`, `REQUEST_INSTALL_PACKAGES`
- `assets/map_style.json` is intentionally a minimal offline dark canvas with
  no remote `glyphs` or tile server — remote style fonts aren't fetched; add an
  offline MBTiles/PMTiles source + local PBF glyphs if offline vector labels
  beyond basic rendering are needed.

## Verification

- `flutter analyze` — static analysis across `lib/` and `test/`
- `flutter test` — unit and widget tests (native `RenderService.renderPage` requires `libpdfium.so` at runtime and skips automatically on headless hosts where PDFium is absent)
- APK builds run in GitHub Actions (`.github/workflows/build-apk.yml`) or on a host with the Android SDK/Gradle toolchain.

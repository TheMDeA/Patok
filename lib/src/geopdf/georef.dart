import 'dart:math' as math;

import 'package:proj4dart/proj4dart.dart' as proj4;

import '../models.dart';
import 'pdf_model.dart';
import 'pdf_parser.dart';

/// Fits an affine transform `u = a*x + b*y + c`, `v = d*x + e*y + f`
/// through point pairs using centered least squares (min 3 non-collinear points).
///
/// Returns [a, b, c, d, e, f].
List<double> fitAffine(
  List<math.Point<double>> src,
  List<math.Point<double>> dst,
) {
  if (src.length != dst.length || src.length < 3) {
    throw ArgumentError('Need at least 3 point pairs');
  }
  // Center src and dst around their centroids to keep the normal equations
  // well-conditioned even when coordinates are large (e.g. UTM eastings).
  final n = src.length.toDouble();
  double mx = 0, my = 0, mu = 0, mv = 0;
  for (var i = 0; i < src.length; i++) {
    mx += src[i].x;
    my += src[i].y;
    mu += dst[i].x;
    mv += dst[i].y;
  }
  mx /= n;
  my /= n;
  mu /= n;
  mv /= n;

  double sxx = 0, sxy = 0, sx = 0, syy = 0, sy = 0;
  double sxu = 0, syu = 0, su = 0;
  double sxv = 0, syv = 0, sv = 0;
  for (var i = 0; i < src.length; i++) {
    final x = src[i].x - mx, y = src[i].y - my;
    final u = dst[i].x - mu, v = dst[i].y - mv;
    sxx += x * x;
    sxy += x * y;
    sx += x;
    syy += y * y;
    sy += y;
    sxu += x * u;
    syu += y * u;
    su += u;
    sxv += x * v;
    syv += y * v;
    sv += v;
  }
  final abc = _solve3([sxx, sxy, sx, sxy, syy, sy, sx, sy, n], [sxu, syu, su]);
  final def = _solve3([sxx, sxy, sx, sxy, syy, sy, sx, sy, n], [sxv, syv, sv]);
  final a = abc[0], b = abc[1], c = mu + abc[2] - a * mx - b * my;
  final d = def[0], e = def[1], f = mv + def[2] - d * mx - e * my;
  final fit = [a, b, c, d, e, f];
  // Check the fit actually passes through the control points, relative to the
  // destination span so the test is scale-invariant.
  var maxResidual = 0.0;
  var minU = dst[0].x, maxU = dst[0].x, minV = dst[0].y, maxV = dst[0].y;
  for (var i = 0; i < src.length; i++) {
    final u = fit[0] * src[i].x + fit[1] * src[i].y + fit[2];
    final v = fit[3] * src[i].x + fit[4] * src[i].y + fit[5];
    maxResidual = math.max(
      maxResidual,
      math.max((u - dst[i].x).abs(), (v - dst[i].y).abs()),
    );
    minU = math.min(minU, dst[i].x);
    maxU = math.max(maxU, dst[i].x);
    minV = math.min(minV, dst[i].y);
    maxV = math.max(maxV, dst[i].y);
  }
  final span = math.max(maxU - minU, maxV - minV);
  if (span > 0 && maxResidual > 0.05 * span) {
    throw ArgumentError(
      'Poor affine fit: max residual $maxResidual exceeds 5% of the '
      'control-point span $span',
    );
  }
  return fit;
}

/// Solves a 3x3 linear system given row-major [m] and [rhs].
List<double> _solve3(List<double> m, List<double> rhs) {
  final maxDiag = math.max(m[0].abs(), math.max(m[4].abs(), m[8].abs()));
  final tol = 1e-12 * math.max(1.0, maxDiag);
  // Gaussian elimination with partial pivoting.
  final a = [
    [m[0], m[1], m[2], rhs[0]],
    [m[3], m[4], m[5], rhs[1]],
    [m[6], m[7], m[8], rhs[2]],
  ];
  for (var col = 0; col < 3; col++) {
    var pivot = col;
    for (var row = col + 1; row < 3; row++) {
      if (a[row][col].abs() > a[pivot][col].abs()) pivot = row;
    }
    if (a[pivot][col].abs() < tol) {
      throw ArgumentError('Singular system: control points are collinear');
    }
    final tmp = a[col];
    a[col] = a[pivot];
    a[pivot] = tmp;
    for (var row = col + 1; row < 3; row++) {
      final f = a[row][col] / a[col][col];
      for (var k = col; k < 4; k++) {
        a[row][k] -= f * a[col][k];
      }
    }
  }
  final x = List<double>.filled(3, 0);
  for (var row = 2; row >= 0; row--) {
    var s = a[row][3];
    for (var k = row + 1; k < 3; k++) {
      s -= a[row][k] * x[k];
    }
    x[row] = s / a[row][row];
  }
  return x;
}

List<double> _numbers(PdfObject? obj) {
  final arr = obj is PdfArray ? obj : null;
  if (arr == null) throw PdfParseException('Expected number array');
  return arr.numbers;
}

List<math.Point<double>> _pairs(List<double> nums) {
  if (nums.length % 2 != 0) {
    throw PdfParseException('Odd number of coordinates');
  }
  return [
    for (var i = 0; i < nums.length; i += 2) math.Point(nums[i], nums[i + 1]),
  ];
}

/// True when LPTS look like viewport-normalized coordinates (~0..1,
/// Avenza-style) rather than page points (hundreds of points).
///
/// The threshold must stay close to the normalized range: page-points
/// LPTS on a small page (say a 40x40pt viewport) are also "small", and
/// the old < 50 cutoff misclassified those as normalized and folded a
/// bogus BBox scaling into the affine. Normalized coordinates live in
/// [0, 1] (allowing a little overshoot); any real page-points control
/// set spans far more than 2pt.
bool _looksNormalized(List<math.Point<double>> lpts) {
  var m = 0.0;
  for (final p in lpts) {
    m = math.max(m, math.max(p.x.abs(), p.y.abs()));
  }
  return m < 2;
}

/// Extracts georeferencing from every page of a parsed PDF.
///
/// Supports:
/// * OGC/Adobe style: page /VP -> /Measure /Subtype /GEO
///   (GPTS lon/lat, LPTS page coords).
/// * TerraGo style: page /LGIDict with /CTM (preferred) or /Registration,
///   plus /Projection /WKT (or /ProjectionType).
class GeorefExtractor {
  GeorefExtractor(this._parser);
  final PdfParser _parser;

  PdfObject _deref(PdfObject? o) => _parser.deref(o);

  /// Human-readable reasons why pages were skipped by the last
  /// [extractAll] call, e.g. `Page 1: viewport: Singular system...`.
  /// Pages with no georeferencing at all are not listed here.
  final List<String> pageErrors = [];

  /// Same as [PdfDict.number]/[stringValue]/[nameValue], but resolves
  /// indirect references first: a value stored as `4 0 R` must not be
  /// silently treated as absent.
  double? _numberValue(PdfDict d, String key) {
    final v = _deref(d[key]);
    return v is PdfNumber ? v.value : null;
  }

  String? _stringValue(PdfDict d, String key) {
    final v = _deref(d[key]);
    if (v is PdfString) return v.value;
    if (v is PdfHexString) return v.asLatin1;
    return null;
  }

  String? _nameValue(PdfDict d, String key) {
    final v = _deref(d[key]);
    return v is PdfName ? v.name : null;
  }

  /// Returns georeferencing for each page that has any, in page order.
  /// A page whose georeferencing is broken is skipped (and reported in
  /// [pageErrors]) instead of aborting the whole import.
  List<PageGeoref> extractAll() {
    final result = <PageGeoref>[];
    pageErrors.clear();
    final pages = _parser.pages;
    for (var i = 0; i < pages.length; i++) {
      try {
        final g = _extractPage(pages[i], i);
        if (g != null) result.add(g);
      } catch (e) {
        pageErrors.add('Page ${i + 1}: $e');
      }
    }
    return result;
  }

  /// Shifts a PDF user-space affine so (0, 0) corresponds to the page box
  /// origin ([ox], [oy]) rather than raw PDF user origin (0, 0).
  PageGeoref _shiftOrigin(PageGeoref g, double ox, double oy) {
    if (ox == 0 && oy == 0) return g;
    return PageGeoref(
      pageIndex: g.pageIndex,
      pageWidthPt: g.pageWidthPt,
      pageHeightPt: g.pageHeightPt,
      rotation: g.rotation,
      kind: g.kind,
      a: g.a,
      b: g.b,
      c: g.c + g.a * ox + g.b * oy,
      d: g.d,
      e: g.e,
      f: g.f + g.d * ox + g.e * oy,
      srcIsLonLat: g.srcIsLonLat,
      srcWkt: g.srcWkt,
      crsDescription: g.crsDescription,
    );
  }

  static bool _isWgs84Geographic(String wkt) {
    final upper = wkt.trimLeft().toUpperCase();
    if (!upper.startsWith('GEOGCS')) return false;
    if (upper.contains('WGS_1984') ||
        upper.contains('WGS 84') ||
        upper.contains('WGS84') ||
        upper.contains('"4326"')) {
      return true;
    }
    // Plain minimal GEOGCS without TOWGS84 or non-WGS84 datum cannot be
    // usefully transformed; only treat explicit non-WGS84 datums as
    // needing proj4.
    return !upper.contains('DATUM[');
  }

  PageGeoref? _extractPage(PdfDict page, int pageIndex) {
    // Failures of individual viewports / LGIDicts are collected here and
    // only reported if the page yields no georeferencing at all: a page
    // whose first viewport is broken but whose second one works still
    // imports cleanly.
    final attemptErrors = <String>[];
    final mediaBox = _deref(page['MediaBox']);
    double mx0 = 0, my0 = 0, mx1 = 612, my1 = 792; // default Letter
    if (mediaBox is PdfArray && mediaBox.items.length >= 4) {
      final n = mediaBox.numbers;
      mx0 = math.min(n[0], n[2]);
      mx1 = math.max(n[0], n[2]);
      my0 = math.min(n[1], n[3]);
      my1 = math.max(n[1], n[3]);
    }
    var ox = mx0, oy = my0;
    var w = mx1 - mx0, h = my1 - my0;
    final cropBox = _deref(page['CropBox']);
    if (cropBox is PdfArray && cropBox.items.length >= 4) {
      final n = cropBox.numbers;
      final cx0 = math.max(mx0, math.min(n[0], n[2]));
      final cx1 = math.min(mx1, math.max(n[0], n[2]));
      final cy0 = math.max(my0, math.min(n[1], n[3]));
      final cy1 = math.min(my1, math.max(n[1], n[3]));
      if (cx1 > cx0 && cy1 > cy0) {
        ox = cx0;
        oy = cy0;
        w = cx1 - cx0;
        h = cy1 - cy0;
      }
    }
    final rotation = ((_numberValue(page, 'Rotate')?.toInt() ?? 0) % 360 + 360) % 360;

    // 1. OGC style: /VP viewports with /Measure /Subtype /GEO.
    // Evaluate all valid viewports and keep the largest /BBox so an inset
    // or locator map listed first doesn't shadow the main map.
    final vp = _deref(page['VP']);
    final vps = <PdfDict>[];
    if (vp is PdfArray) {
      for (final v in vp.items) {
        final d = _deref(v);
        if (d is PdfDict) vps.add(d);
      }
    } else if (vp is PdfDict) {
      vps.add(vp);
    }
    ({double area, PageGeoref georef})? bestOgc;
    for (final v in vps) {
      try {
        final measure = _deref(v['Measure']);
        if (measure is! PdfDict || _nameValue(measure, 'Subtype') != 'GEO') {
          continue;
        }
        final gpts = _pairs(_numbers(_deref(measure['GPTS'])));
        final lpts = _pairs(_numbers(_deref(measure['LPTS'])));
        if (gpts.length < 3 || lpts.length < 3) continue;
        final count = math.min(gpts.length, lpts.length);

        final gcs = _deref(measure['GCS']);
        String? wkt;
        String? desc;
        String? gcsType;
        if (gcs is PdfDict) {
          wkt = _stringValue(gcs, 'WKT');
          gcsType = _nameValue(gcs, 'Type');
          final epsg = _numberValue(gcs, 'EPSG')?.toInt();
          if (epsg != null) desc = 'EPSG:$epsg';
        }
        final isProjWkt = wkt != null &&
            wkt.trimLeft().toUpperCase().startsWith('PROJCS');
        final gptsOutOfLatLon =
            gpts.any((p) => p.x.abs() > 90 || p.y.abs() > 180);
        final projectedGpts =
            (gcsType == 'PROJCS' || isProjWkt) && gptsOutOfLatLon;

        // Geographic GPTS are (latitude, longitude) per ISO 32000; swap to
        // (lon, lat). Projected PDF 2.0 GPTS are (easting, northing).
        final geo = <math.Point<double>>[
          for (var i = 0; i < count; i++)
            projectedGpts
                ? math.Point(gpts[i].x, gpts[i].y)
                : math.Point(gpts[i].y, gpts[i].x),
        ];
        var fit = fitAffine(lpts.take(count).toList(), geo);
        double area = w * h;
        final bbox = _deref(v['BBox']);
        if (bbox is PdfArray) {
          final n = bbox.numbers;
          if (n.length >= 4) {
            final xlo = math.min(n[0], n[2]);
            final xhi = math.max(n[0], n[2]);
            final ylo = math.min(n[1], n[3]);
            final yhi = math.max(n[1], n[3]);
            final bw = xhi - xlo, bh = yhi - ylo;
            if (bw > 0 && bh > 0) {
              area = bw * bh;
              if (_looksNormalized(lpts)) {
                // LPTS y runs DOWN from the top of the viewport (yhi), not up
                // from the bottom: verified against real Avenza files.
                fit = [
                  fit[0] / bw,
                  -fit[1] / bh,
                  fit[2] - fit[0] * xlo / bw + fit[1] * yhi / bh,
                  fit[3] / bw,
                  -fit[4] / bh,
                  fit[5] - fit[3] * xlo / bw + fit[4] * yhi / bh,
                ];
              }
            }
          }
        }
        var srcIsLonLat = true;
        if (projectedGpts) {
          if (wkt == null || wkt.isEmpty) {
            throw PdfParseException(
                'Projected OGC viewport is missing /GCS /WKT');
          }
          srcIsLonLat = false;
        } else if (wkt != null && wkt.isNotEmpty && !_isWgs84Geographic(wkt)) {
          // Verify proj4 can parse non-WGS84 geographic WKT before relying on it.
          try {
            _cachedProjection(wkt);
            srcIsLonLat = false;
          } catch (_) {
            srcIsLonLat = true;
          }
        }
        final cand = _shiftOrigin(
          PageGeoref(
            pageIndex: pageIndex,
            pageWidthPt: w,
            pageHeightPt: h,
            rotation: rotation,
            kind: GeorefKind.ogc,
            a: fit[0],
            b: fit[1],
            c: fit[2],
            d: fit[3],
            e: fit[4],
            f: fit[5],
            srcIsLonLat: srcIsLonLat,
            srcWkt: wkt,
            crsDescription: desc ?? 'WGS 84',
          ),
          ox,
          oy,
        );
        if (bestOgc == null || area > bestOgc.area) {
          bestOgc = (area: area, georef: cand);
        }
      } catch (e) {
        attemptErrors.add('viewport: $e');
      }
    }
    if (bestOgc != null) return bestOgc.georef;

    // 2. TerraGo style: /LGIDict.
    final lgiObj = _deref(page['LGIDict']);
    final lgis = <PdfDict>[];
    if (lgiObj is PdfArray) {
      for (final e in lgiObj.items) {
        final d = _deref(e);
        if (d is PdfDict) lgis.add(d);
      }
    } else if (lgiObj is PdfDict) {
      lgis.add(lgiObj);
    }
    ({double area, PageGeoref georef})? bestLgi;
    for (final lgi in lgis) {
      try {
        String? wkt;
        String? desc;
        bool srcIsLonLat = false;
        final proj = _deref(lgi['Projection']);
        if (proj is PdfDict) {
          wkt = _stringValue(proj, 'WKT');
          desc = _describeTerraGoProjection(proj);
          if (wkt == null || wkt.isEmpty) {
            final resolved = _synthesizeTerraGoProj(proj);
            srcIsLonLat = resolved.$1;
            wkt = resolved.$2;
          }
        }
        if (!srcIsLonLat && (wkt == null || wkt.isEmpty)) {
          throw PdfParseException(
              'TerraGo /LGIDict projection is missing /WKT');
        }

        double lgiArea = w * h;
        final neat = _deref(lgi['Neatline']);
        if (neat is PdfArray && neat.items.length >= 4) {
          final pts = _pairs(neat.numbers);
          if (pts.length >= 3) {
            var minX = pts[0].x, maxX = pts[0].x;
            var minY = pts[0].y, maxY = pts[0].y;
            for (final p in pts) {
              minX = math.min(minX, p.x);
              maxX = math.max(maxX, p.x);
              minY = math.min(minY, p.y);
              maxY = math.max(maxY, p.y);
            }
            lgiArea = (maxX - minX) * (maxY - minY);
          }
        }

        final ctmObj = _deref(lgi['CTM']);
        if (ctmObj is PdfArray && ctmObj.items.length == 6) {
          // /CTM is PDF matrix [a b c d e f]:
          // sx = m[0]*x + m[2]*y + m[4], sy = m[1]*x + m[3]*y + m[5].
          final m = ctmObj.numbers;
          final cand = _shiftOrigin(
            PageGeoref(
              pageIndex: pageIndex,
              pageWidthPt: w,
              pageHeightPt: h,
              rotation: rotation,
              kind: GeorefKind.terraGo,
              a: m[0],
              b: m[2],
              c: m[4],
              d: m[1],
              e: m[3],
              f: m[5],
              srcIsLonLat: srcIsLonLat,
              srcWkt: wkt,
              crsDescription: desc,
            ),
            ox,
            oy,
          );
          if (bestLgi == null || lgiArea > bestLgi.area) {
            bestLgi = (area: lgiArea, georef: cand);
          }
          continue;
        }

        final regObj = _deref(lgi['Registration']);
        if (regObj is PdfArray) {
          final (src, dst) = _extractRegistrationPairs(regObj);
          if (src.length >= 3) {
            final fit = fitAffine(src, dst);
            final cand = _shiftOrigin(
              PageGeoref(
                pageIndex: pageIndex,
                pageWidthPt: w,
                pageHeightPt: h,
                rotation: rotation,
                kind: GeorefKind.terraGo,
                a: fit[0],
                b: fit[1],
                c: fit[2],
                d: fit[3],
                e: fit[4],
                f: fit[5],
                srcIsLonLat: srcIsLonLat,
                srcWkt: wkt,
                crsDescription: desc,
              ),
              ox,
              oy,
            );
            if (bestLgi == null || lgiArea > bestLgi.area) {
              bestLgi = (area: lgiArea, georef: cand);
            }
          }
        }
      } catch (e) {
        attemptErrors.add('LGIDict: $e');
      }
    }
    if (bestLgi != null) return bestLgi.georef;
    if (attemptErrors.isNotEmpty) {
      pageErrors.add('Page ${pageIndex + 1}: ${attemptErrors.join('; ')}');
    }
    return null;
  }

  /// Extracts (src, dst) point pairs from either a flat `/Registration`
  /// array `[x y X Y ...]` or nested quadruples `[[x y X Y] ...]`.
  (List<math.Point<double>>, List<math.Point<double>>) _extractRegistrationPairs(
    PdfArray regObj,
  ) {
    final src = <math.Point<double>>[];
    final dst = <math.Point<double>>[];
    if (regObj.items.isNotEmpty && _deref(regObj.items.first) is PdfArray) {
      for (final item in regObj.items) {
        final pair = _deref(item);
        if (pair is! PdfArray) continue;
        final n = pair.numbers;
        if (n.length >= 4) {
          src.add(math.Point(n[0], n[1]));
          dst.add(math.Point(n[2], n[3]));
        }
      }
      return (src, dst);
    }
    final nums = regObj.numbers;
    if (nums.length >= 12 && nums.length % 4 == 0) {
      for (var i = 0; i < nums.length; i += 4) {
        src.add(math.Point(nums[i], nums[i + 1]));
        dst.add(math.Point(nums[i + 2], nums[i + 3]));
      }
    }
    return (src, dst);
  }

  /// Synthesizes a proj4 string (or geographic flag) from TerraGo's legacy
  /// `/ProjectionType` / `/Zone` / `/Hemisphere` keys when `/WKT` is absent.
  (bool srcIsLonLat, String? wkt) _synthesizeTerraGoProj(PdfDict proj) {
    final type = (_stringValue(proj, 'ProjectionType') ??
            _nameValue(proj, 'ProjectionType'))
        ?.toUpperCase();
    if (type == 'GE' || type == 'GEOGRAPHIC') {
      return (true, null);
    }
    if (type == 'UT' || type == 'UTM') {
      final zone = _numberValue(proj, 'Zone')?.toInt();
      if (zone != null && zone >= 1 && zone <= 60) {
        final hemi = (_stringValue(proj, 'Hemisphere') ??
                _nameValue(proj, 'Hemisphere') ??
                '')
            .toUpperCase();
        final fn = _numberValue(proj, 'FalseNorthing');
        final south = hemi.startsWith('S') || (fn != null && fn > 5000000);
        return (
          false,
          '+proj=utm +zone=$zone +datum=WGS84 +units=m +no_defs'
              '${south ? ' +south' : ''}',
        );
      }
    }
    throw PdfParseException('TerraGo /LGIDict projection is missing /WKT');
  }

  String? _describeTerraGoProjection(PdfDict proj) {
    final type =
        _stringValue(proj, 'ProjectionType') ??
        _nameValue(proj, 'ProjectionType');
    final datum = _stringValue(proj, 'Datum') ?? _nameValue(proj, 'Datum');
    final zone = _numberValue(proj, 'Zone')?.toInt();
    final parts = <String>[];
    if (type != null) parts.add(type);
    if (zone != null) parts.add('zone $zone');
    if (datum != null) parts.add(datum);
    return parts.isEmpty ? null : parts.join(' ');
  }
}

/// Inverse of the rotation step in [pixelToUserSpace]: PDF user space
/// (points, origin bottom-left) -> rotated page space (points).
/// Used to locate a lon/lat region inside the rendered (rotated) bitmap
/// for the high-detail re-render.
math.Point<double> userToRotatedPoint(
  double ux,
  double uy, {
  required double pageW,
  required double pageH,
  required int rotation,
}) {
  switch (rotation) {
    case 90:
      return math.Point(uy, pageW - ux);
    case 180:
      return math.Point(pageW - ux, pageH - uy);
    case 270:
      return math.Point(pageH - uy, ux);
    default:
      return math.Point(ux, uy);
  }
}

/// PDF user space (points) -> rotated bitmap pixels at [scale] px/pt.
/// [fullH] is the virtual full bitmap height in pixels. Inverse of the
/// pixel mapping in [pixelToUserSpace].
math.Point<double> userToRotatedPx(
  double ux,
  double uy, {
  required double scale,
  required double pageW,
  required double pageH,
  required int rotation,
  required double fullH,
}) {
  final r = userToRotatedPoint(
    ux,
    uy,
    pageW: pageW,
    pageH: pageH,
    rotation: rotation,
  );
  return math.Point(r.x * scale, fullH - r.y * scale);
}

/// Maps a rendered-bitmap pixel to unrotated PDF user space (points).
///
/// PDFium applies /Rotate when rendering, so the bitmap's dimensions are
/// the *rotated* page dimensions. [imgW]/[imgH] are bitmap pixels,
/// [pageW]/[pageH] are unrotated page size in points.
math.Point<double> pixelToUserSpace({
  required double px,
  required double py,
  required double imgW,
  required double imgH,
  required double pageW,
  required double pageH,
  required int rotation,
}) {
  // First: pixel -> rotated user space (origin top-left -> bottom-left).
  final sx = imgW / (rotation == 90 || rotation == 270 ? pageH : pageW);
  final sy = imgH / (rotation == 90 || rotation == 270 ? pageW : pageH);
  final rx = px / sx;
  final ry = (imgH - py) / sy;
  // Then unrotate into unrotated user space.
  switch (rotation) {
    case 90:
      return math.Point(pageW - ry, rx);
    case 180:
      return math.Point(pageW - rx, pageH - ry);
    case 270:
      return math.Point(ry, pageH - rx);
    default:
      return math.Point(rx, ry);
  }
}

/// Cache of parsed projections keyed by their WKT/proj-string, so the
/// same CRS isn't re-parsed for every corner (4x per base render, 4x
/// per detail render, plus import). Bounded; the oldest entry is evicted
/// first. Projections are safe to share: [proj4.Projection.transform]
/// does not mutate them.
final _projectionCache = <String, proj4.Projection>{};
const _projectionCacheMax = 16;

proj4.Projection _cachedProjection(String spec) {
  final hit = _projectionCache[spec];
  if (hit != null) return hit;
  late final proj4.Projection parsed;
  try {
    parsed = proj4.Projection.parse(spec);
  } catch (e) {
    throw ArgumentError('Invalid projection definition: $e');
  }
  if (_projectionCache.length >= _projectionCacheMax) {
    _projectionCache.remove(_projectionCache.keys.first);
  }
  _projectionCache[spec] = parsed;
  return parsed;
}

/// Inverse of [toLonLat]: WGS84 lon/lat -> source-CRS coordinates.
/// Used to map a visible map region back into PDF page space for the
/// high-detail re-render. A null/empty [wkt] means the input is already
/// in the source CRS (identity). An unparsable WKT or a non-finite
/// result throws [ArgumentError] instead of silently returning the
/// input unchanged: storing easting-as-degrees would place the map in
/// the wrong ocean.
math.Point<double> toProjected(double lon, double lat, String? wkt) {
  if (wkt == null || wkt.isEmpty) {
    return math.Point(lon, lat);
  }
  final src = _cachedProjection(wkt);
  final p = proj4.Projection.WGS84.transform(src, proj4.Point(x: lon, y: lat));
  if (!p.x.isFinite || !p.y.isFinite) {
    throw ArgumentError(
      'Projection produced a non-finite result for ($lon, $lat)',
    );
  }
  return math.Point(p.x, p.y);
}

/// Inverts the page affine transform: source-CRS (sx, sy) -> PDF user
/// space (points). Throws [StateError] when the transform is degenerate.
math.Point<double> inverseAffine(PageGeoref georef, double sx, double sy) {
  final det = georef.a * georef.e - georef.b * georef.d;
  if (det.abs() < 1e-12) {
    throw StateError('Degenerate page transform');
  }
  final dx = sx - georef.c;
  final dy = sy - georef.f;
  return math.Point(
    (georef.e * dx - georef.b * dy) / det,
    (-georef.d * dx + georef.a * dy) / det,
  );
}

/// Converts a source-CRS coordinate to WGS84 lon/lat using [wkt].
/// A null/empty [wkt] means the input is already lon/lat (identity).
/// An unparsable WKT or a non-finite result throws [ArgumentError]
/// instead of silently returning the input unchanged: a TerraGo page
/// with a bad/missing WKT used to import with corners like
/// lon=500000, lat=9200000 stored in the library.
math.Point<double> toLonLat(double sx, double sy, String? wkt) {
  if (wkt == null || wkt.isEmpty) {
    return math.Point(sx, sy);
  }
  final src = _cachedProjection(wkt);
  final p = src.transform(proj4.Projection.WGS84, proj4.Point(x: sx, y: sy));
  if (!p.x.isFinite || !p.y.isFinite) {
    throw ArgumentError(
      'Projection produced a non-finite result for ($sx, $sy)',
    );
  }
  return math.Point(p.x, p.y);
}

/// Formats a lon/lat as UTM (e.g. "50S 412300mE 9234500mN").
/// Falls back to a lat/lon string when the transform fails or outside UTM range.
String formatUtm(double lon, double lat) {
  if (!lon.isFinite || !lat.isFinite || lat < -80 || lat > 84) {
    return '${lat.toStringAsFixed(5)}, ${lon.toStringAsFixed(5)}';
  }
  try {
    final zone = (((lon + 180) / 6).floor() + 1).clamp(1, 60);
    final south = lat < 0;
    final proj = _cachedProjection(
      '+proj=utm +zone=$zone +datum=WGS84 +units=m +no_defs'
      '${south ? ' +south' : ''}',
    );
    final p = proj4.Projection.WGS84.transform(
      proj,
      proj4.Point(x: lon, y: lat),
    );
    if (!p.x.isFinite || !p.y.isFinite) {
      return '${lat.toStringAsFixed(5)}, ${lon.toStringAsFixed(5)}';
    }
    final hemi = south ? 'S' : 'N';
    return '$zone$hemi ${p.x.toStringAsFixed(0)}mE '
        '${p.y.toStringAsFixed(0)}mN';
  } catch (_) {
    return '${lat.toStringAsFixed(5)}, ${lon.toStringAsFixed(5)}';
  }
}

/// Geodesic polygon area in square meters for (lon, lat) vertices.
/// Equirectangular projection centered on the first vertex + shoelace —
/// eliminates catastrophic float cancellation on small parcels.
/// Returns 0 for < 3 vertices.
double polygonAreaSqMeters(List<List<double>> lonLat) {
  if (lonLat.length < 3) return 0;
  var latSum = 0.0;
  for (final p in lonLat) {
    latSum += p[1];
  }
  final cosLat = math.cos(latSum / lonLat.length * math.pi / 180);
  const r = 6371000.0;
  const k = math.pi / 180;
  final lon0 = lonLat[0][0];
  final lat0 = lonLat[0][1];
  var area = 0.0;
  for (var i = 0; i < lonLat.length; i++) {
    final p1 = lonLat[i];
    final p2 = lonLat[(i + 1) % lonLat.length];
    final x1 = r * (p1[0] - lon0) * k * cosLat;
    final y1 = r * (p1[1] - lat0) * k;
    final x2 = r * (p2[0] - lon0) * k * cosLat;
    final y2 = r * (p2[1] - lat0) * k;
    area += x1 * y2 - x2 * y1;
  }
  return area.abs() / 2;
}

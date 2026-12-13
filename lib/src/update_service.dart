import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// In-app update check against the public GitHub releases feed, plus
/// in-app APK download and install (no browser involved).
///
/// Flow: [checkForUpdate] -> if an [UpdateInfo] comes back, show the update
/// sheet -> [downloadAndInstall] streams the APK with progress, then hands
/// it to Android's installer through the `patok/update` method channel.
/// Android shows a one-time "allow installs from this app" system prompt on
/// first use (OS requirement, can't be skipped).
class UpdateInfo {
  const UpdateInfo({
    required this.version,
    required this.tag,
    required this.releaseNotes,
    required this.apkUrl,
    required this.releaseUrl,
  });

  /// Latest version without the leading "v", e.g. "1.0.2".
  final String version;

  /// Full tag, e.g. "v1.0.2".
  final String tag;

  /// Release notes (changelog markdown) from GitHub.
  final String releaseNotes;

  /// Direct download URL of the release APK.
  final String apkUrl;

  /// Fallback: the release page on github.com.
  final String releaseUrl;
}

const _releasesUrl =
    'https://api.github.com/repos/TheMDeA/Patok/releases/latest';

const _updateChannel = MethodChannel('patok/update');

/// Numeric SemVer comparison: "1.0.10" > "1.0.9", stable "1.1.0" >
/// pre-release "1.1.0-beta.1". Build metadata ("+3") is ignored.
bool isNewerVersion(String latest, String current) {
  (List<int>, List<String>?) parse(String v) {
    final noBuild =
        v.trim().replaceFirst(RegExp(r'^[vV]'), '').split('+').first;
    final dash = noBuild.indexOf('-');
    final coreStr = dash >= 0 ? noBuild.substring(0, dash) : noBuild;
    final preStr = dash >= 0 ? noBuild.substring(dash + 1) : null;
    final core = coreStr
        .split('.')
        .map((p) => int.tryParse(p.replaceAll(RegExp(r'[^0-9]'), '')) ?? 0)
        .toList();
    final pre =
        (preStr != null && preStr.isNotEmpty) ? preStr.split('.') : null;
    return (core, pre);
  }

  final (lc, lPre) = parse(latest);
  final (cc, cPre) = parse(current);
  for (var i = 0; i < lc.length || i < cc.length; i++) {
    final lv = i < lc.length ? lc[i] : 0;
    final cv = i < cc.length ? cc[i] : 0;
    if (lv != cv) return lv > cv;
  }
  if (lPre == null && cPre == null) return false;
  if (lPre == null) return true;
  if (cPre == null) return false;
  for (var i = 0; i < lPre.length && i < cPre.length; i++) {
    final li = int.tryParse(lPre[i]);
    final ci = int.tryParse(cPre[i]);
    if (li != null && ci != null) {
      if (li != ci) return li > ci;
    } else if (li != null) {
      return false;
    } else if (ci != null) {
      return true;
    } else {
      final cmp = lPre[i].compareTo(cPre[i]);
      if (cmp != 0) return cmp > 0;
    }
  }
  return lPre.length > cPre.length;
}

/// Returns the installed app version, e.g. "1.0.2".
Future<String> installedVersion() async {
  final info = await PackageInfo.fromPlatform();
  return info.version;
}

/// Checks GitHub for the latest release. Returns [UpdateInfo] when a newer
/// version exists, null when up to date. Throws on network/API errors.
Future<UpdateInfo?> checkForUpdate() async {
  final current = await installedVersion();
  final res = await http.get(
    Uri.parse(_releasesUrl),
    headers: {
      'Accept': 'application/vnd.github+json',
      // GitHub rejects API requests without a User-Agent (403).
      'User-Agent': 'Patok/$current',
    },
  ).timeout(const Duration(seconds: 15));
  if (res.statusCode != 200) {
    throw HttpException(
        'GitHub API returned ${res.statusCode}', uri: Uri.parse(_releasesUrl));
  }
  final json = jsonDecode(res.body) as Map<String, dynamic>;
  final tag = (json['tag_name'] as String? ?? '').trim();
  final version = tag.replaceFirst(RegExp(r'^v'), '');
  if (version.isEmpty || !isNewerVersion(version, current)) return null;

  // Prefer the CI-built APK; fall back to the first .apk asset when a
  // release attaches several (e.g. per-ABI splits).
  String? apkUrl;
  String? firstApkUrl;
  for (final a in (json['assets'] as List? ?? const [])) {
    final name = (a['name'] as String? ?? '').toLowerCase();
    final url = a['browser_download_url'] as String?;
    if (name.endsWith('.apk') && url != null) {
      firstApkUrl ??= url;
      if (name == 'app-release.apk') {
        apkUrl = url;
        break;
      }
    }
  }
  apkUrl ??= firstApkUrl;
  return UpdateInfo(
    version: version,
    tag: tag,
    releaseNotes: (json['body'] as String? ?? '').trim(),
    apkUrl: apkUrl ?? '',
    releaseUrl: (json['html_url'] as String? ?? '').trim(),
  );
}

/// Download progress: 0.0–1.0 fraction (-1 when size unknown) + speed.
class DownloadProgress {
  const DownloadProgress({
    required this.fraction,
    required this.bytesPerSecond,
  });
  final double fraction;
  final double bytesPerSecond;
}

/// File handle for the cached APK of [version]. The file may not exist yet.
Future<File> _apkFile(String version) async {
  final dir = await getTemporaryDirectory();
  final safe = version.replaceAll(RegExp(r'[^0-9A-Za-z._-]'), '_');
  return File('${dir.path}/patok-$safe.apk');
}

/// Removes cached update APKs and `.part` files other than [keepVersion].
Future<void> pruneOldApks({String? keepVersion}) async {
  try {
    final dir = await getTemporaryDirectory();
    final safeKeep = keepVersion?.replaceAll(RegExp(r'[^0-9A-Za-z._-]'), '_');
    final keepApk = safeKeep == null ? null : 'patok-$safeKeep.apk';
    final keepPart = safeKeep == null ? null : 'patok-$safeKeep.apk.part';
    await for (final entity in dir.list()) {
      if (entity is! File) continue;
      final name = entity.path.split(Platform.pathSeparator).last;
      final isPatokApk = name.startsWith('patok-') &&
          (name.endsWith('.apk') || name.endsWith('.apk.part'));
      if (!isPatokApk) continue;
      if (name == keepApk || name == keepPart) continue;
      try {
        await entity.delete();
      } catch (_) {}
    }
  } catch (_) {}
}

/// Total bytes of cached update APKs / `.part` files in the temp directory.
Future<int> cachedUpdateBytes() async {
  try {
    final dir = await getTemporaryDirectory();
    var total = 0;
    await for (final entity in dir.list()) {
      if (entity is! File) continue;
      final name = entity.path.split(Platform.pathSeparator).last;
      if (name.startsWith('patok-') &&
          (name.endsWith('.apk') || name.endsWith('.apk.part'))) {
        try {
          total += await entity.length();
        } catch (_) {}
      }
    }
    return total;
  } catch (_) {
    return 0;
  }
}

/// True when a complete APK for [version] is already cached — e.g. the
/// download finished but the Android install prompt was dismissed.
/// Existence alone isn't enough: a truncated download must not be
/// mistaken for a finished one, so the file must also look like a valid
/// APK (ZIP local header + end-of-central-directory record).
Future<bool> isApkCached(String version) async {
  final file = await _apkFile(version);
  if (!await file.exists()) return false;
  return _looksLikeApk(file);
}

Future<bool> _looksLikeApk(File file) async {
  try {
    final len = await file.length();
    if (len < 22) return false;
    final raf = await file.open();
    try {
      final head = await raf.read(4);
      if (head.length < 4 ||
          head[0] != 0x50 ||
          head[1] != 0x4B ||
          head[2] != 0x03 ||
          head[3] != 0x04) {
        return false;
      }
      // The end-of-central-directory record (PK\x05\x06) sits in the
      // last 64 KB + 22 bytes; a truncated file doesn't have it.
      final tailLen = len < 65557 ? len : 65557;
      await raf.setPosition(len - tailLen);
      final tail = await raf.read(tailLen);
      for (var i = tail.length - 22; i >= 0; i--) {
        if (tail[i] == 0x50 &&
            tail[i + 1] == 0x4B &&
            tail[i + 2] == 0x05 &&
            tail[i + 3] == 0x06) {
          return true;
        }
      }
      return false;
    } finally {
      await raf.close();
    }
  } catch (_) {
    return false;
  }
}

/// Streams the APK into the cache with progress, writing to a `.part` file
/// first and renaming on completion so a partial download is never mistaken
/// for a finished one.
///
/// Resumes from an existing `.part` file via the HTTP `Range` header, so a
/// dropped connection on weak signal doesn't restart a 50+ MB download
/// from zero. Falls back to a fresh download when the server ignores the
/// range request.
///
/// [isCancelled] is polled between chunks and [onCancelReady] receives an
/// immediate-abort callback that terminates stalled streams without waiting
/// for the 30 s inactivity timeout.
Future<void> downloadApk(
  String apkUrl,
  String version, {
  required void Function(DownloadProgress progress) onProgress,
  bool Function()? isCancelled,
  void Function(void Function() cancelNow)? onCancelReady,
  @visibleForTesting http.Client? client,
}) async {
  final owned = client == null;
  client ??= http.Client();
  var aborted = false;
  Completer<void>? activeDone;
  StreamSubscription<List<int>>? activeSub;

  void cancelNow() {
    aborted = true;
    activeSub?.cancel();
    if (owned) client!.close();
    if (activeDone != null && !activeDone.isCompleted) {
      activeDone.completeError(const DownloadCancelled());
    }
  }

  onCancelReady?.call(cancelNow);

  try {
    final file = await _apkFile(version);
    final part = File('${file.path}.part');
    var resumeFrom = await part.exists() ? await part.length() : 0;

    Future<http.StreamedResponse> sendChecked(int offset) async {
      try {
        return await _sendDownload(client!, apkUrl, resumeFrom: offset);
      } catch (_) {
        if (aborted || isCancelled?.call() == true) {
          throw const DownloadCancelled();
        }
        rethrow;
      }
    }

    http.StreamedResponse res = await sendChecked(resumeFrom);
    Future<void> abortStream(http.StreamedResponse r) =>
        r.stream.listen((_) {}).cancel().catchError((_) {});

    if (aborted || isCancelled?.call() == true) {
      await abortStream(res);
      throw const DownloadCancelled();
    }

    if (res.statusCode == 416 && resumeFrom > 0) {
      // Range not satisfiable (stale part file): abort and start over once.
      await abortStream(res);
      await part.delete();
      resumeFrom = 0;
      res = await sendChecked(0);
    } else if (res.statusCode == 206 && resumeFrom > 0) {
      // Server resumed from a different offset than asked (or omitted
      // Content-Range): discard partial file and start over.
      final start = _rangeStart(res);
      if (start != resumeFrom) {
        await abortStream(res);
        await part.delete();
        resumeFrom = 0;
        res = await sendChecked(0);
      }
    }

    if (aborted || isCancelled?.call() == true) {
      await abortStream(res);
      throw const DownloadCancelled();
    }

    final bool resumed = res.statusCode == 206 && resumeFrom > 0;
    if (res.statusCode != 200 && !resumed) {
      await abortStream(res);
      throw HttpException('Download returned ${res.statusCode}');
    }
    if (!resumed && resumeFrom > 0) {
      // Server ignored the Range header: discard the partial file.
      await part.delete();
      resumeFrom = 0;
    }

    final total = _totalFrom(res, resumeFrom);
    var received = resumeFrom;
    final sw = Stopwatch()..start();
    var lastReport = DateTime.fromMillisecondsSinceEpoch(0);
    final sink = part.openWrite(mode: resumed ? FileMode.append : FileMode.write);
    final done = Completer<void>();
    activeDone = done;
    Timer? stallTimer;

    void resetStallTimer() {
      stallTimer?.cancel();
      stallTimer = Timer(const Duration(seconds: 30), () {
        activeSub?.cancel();
        if (!done.isCompleted) {
          done.completeError(
              TimeoutException('Download stalled', const Duration(seconds: 30)));
        }
      });
    }

    resetStallTimer();
    try {
      activeSub = res.stream.listen(
        (chunk) {
          if (aborted || isCancelled?.call() == true) {
            activeSub?.cancel();
            if (!done.isCompleted) {
              done.completeError(const DownloadCancelled());
            }
            return;
          }
          resetStallTimer();
          sink.add(chunk);
          received += chunk.length;
          // Throttle progress callbacks: one per 100 ms is plenty for the UI.
          final now = DateTime.now();
          if (now.difference(lastReport).inMilliseconds >= 100 ||
              received == total) {
            lastReport = now;
            final secs = sw.elapsedMilliseconds / 1000;
            onProgress(DownloadProgress(
              fraction: total > 0 ? received / total : -1,
              bytesPerSecond: secs > 0 ? (received - resumeFrom) / secs : 0,
            ));
          }
        },
        onError: (Object e, StackTrace st) {
          if (!done.isCompleted) {
            done.completeError(
                aborted ? const DownloadCancelled() : e, st);
          }
        },
        onDone: () {
          if (!done.isCompleted) done.complete();
        },
        cancelOnError: true,
      );
      await done.future;
    } finally {
      stallTimer?.cancel();
      await activeSub?.cancel();
      activeSub = null;
      activeDone = null;
      await sink.close();
    }

    // Verify completion before renaming into place.
    if (total > 0 && received != total) {
      throw HttpException(
          'Download incomplete: received $received of $total bytes');
    }
    if (total <= 0 && !await _looksLikeApk(part)) {
      throw const HttpException('Downloaded APK is incomplete or invalid');
    }
    await part.rename(file.path);
    await pruneOldApks(keepVersion: version);
  } finally {
    if (owned) client.close();
  }
}

/// Start offset of a `Content-Range: bytes <start>-<end>/<total>` header,
/// or null when the header is absent or unparseable.
int? _rangeStart(http.StreamedResponse res) {
  final contentRange = res.headers['content-range'];
  if (contentRange == null) return null;
  final m = RegExp(r'bytes (\d+)-').firstMatch(contentRange);
  return m == null ? null : int.tryParse(m.group(1)!);
}

Future<http.StreamedResponse> _sendDownload(
  http.Client client,
  String apkUrl, {
  required int resumeFrom,
}) async {
  final req = http.Request('GET', Uri.parse(apkUrl));
  req.headers['User-Agent'] = 'Patok';
  if (resumeFrom > 0) req.headers['Range'] = 'bytes=$resumeFrom-';
  return client.send(req).timeout(const Duration(seconds: 30));
}

/// Total download size, accounting for a resumed range response
/// (`Content-Range: bytes 100-999/5000`).
int _totalFrom(http.StreamedResponse res, int resumeFrom) {
  final contentRange = res.headers['content-range'];
  if (contentRange != null) {
    final slash = contentRange.lastIndexOf('/');
    if (slash >= 0) {
      final total = int.tryParse(contentRange.substring(slash + 1));
      if (total != null) return total;
    }
  }
  final len = res.contentLength ?? -1;
  return len > 0 && resumeFrom > 0 ? len + resumeFrom : len;
}

/// Hands the downloaded APK to Android's installer via the `patok/update`
/// method channel.
Future<void> installApk(File file) async {
  await _updateChannel.invokeMethod('installApk', {'path': file.path});
}

/// Downloads the APK to the app cache (reusing it when already cached for
/// [version]) and fires Android's installer.
Future<void> downloadAndInstall(
  String apkUrl, {
  required String version,
  required void Function(DownloadProgress progress) onProgress,
  bool Function()? isCancelled,
  void Function(void Function() cancelNow)? onCancelReady,
  void Function()? onInstalling,
}) async {
  if (apkUrl.isEmpty) {
    throw StateError(
        'This release has no APK attached, so it cannot be installed from the app.');
  }
  if (!await isApkCached(version)) {
    await downloadApk(
      apkUrl,
      version,
      onProgress: onProgress,
      isCancelled: isCancelled,
      onCancelReady: onCancelReady,
    );
  }
  final file = await _apkFile(version);
  if (!await _looksLikeApk(file)) {
    throw const HttpException('Downloaded file is not a valid APK');
  }
  onInstalling?.call();
  await installApk(file);
}

String formatSpeed(double bytesPerSecond) {
  const kb = 1024.0;
  const mb = 1024.0 * 1024.0;
  if (bytesPerSecond >= mb) {
    return '${(bytesPerSecond / mb).toStringAsFixed(1)} MB/s';
  }
  if (bytesPerSecond >= kb) {
    return '${(bytesPerSecond / kb).toStringAsFixed(1)} KB/s';
  }
  return '${bytesPerSecond.toStringAsFixed(0)} B/s';
}

/// Thrown when the user cancels a download (via the sheet's Cancel
/// button). Not an error: the caller reports it neutrally.
class DownloadCancelled implements Exception {
  const DownloadCancelled();
}

/// Cached SharedPreferences instance: every update helper used to await
/// getInstance() separately, one platform-channel round trip each.
Future<SharedPreferences>? _prefsFuture;
Future<SharedPreferences> _prefs() =>
    _prefsFuture ??= SharedPreferences.getInstance();

/// Daily auto-check preference.
Future<bool> get autoCheckUpdate async {
  final prefs = await _prefs();
  return prefs.getBool('autoCheckUpdate') ?? true;
}

Future<void> setAutoCheckUpdate(bool v) async {
  final prefs = await _prefs();
  await prefs.setBool('autoCheckUpdate', v);
}

/// Checks once a day at startup; returns the [UpdateInfo] when an update
/// is available and the user hasn't dismissed it — the caller decides how
/// to surface it (snackbar, never a blocking dialog). Returns null when
/// disabled, throttled, dismissed, up-to-date, or on any failure.
///
/// Call after the first frame (e.g. from the home shell's initState).
Future<UpdateInfo?> maybeAutoCheckUpdate() async {
  final prefs = await _prefs();
  if (!(prefs.getBool('autoCheckUpdate') ?? true)) return null;
  final now = DateTime.now().millisecondsSinceEpoch;
  if (now - (prefs.getInt('lastUpdateCheck') ?? 0) <
      const Duration(days: 1).inMilliseconds) {
    return null;
  }
  try {
    final info = await checkForUpdate();
    // Only stamp the check once it actually ran: a failed check (offline,
    // GitHub hiccup) used to suppress the next attempt for a whole day.
    await prefs.setInt('lastUpdateCheck', now);
    if (info == null) return null;
    if (info.version == prefs.getString('dismissedUpdateVersion')) {
      return null;
    }
    return info;
  } catch (_) {
    return null; // Silent: offline or GitHub hiccup.
  }
}

Future<void> dismissUpdateVersion(String version) async {
  final prefs = await _prefs();
  await prefs.setString('dismissedUpdateVersion', version);
}

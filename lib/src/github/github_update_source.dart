/// An [UpdateSource] reading a repository's GitHub Releases.
library;

import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import '../update_manifest.dart';
import '../update_source.dart';
import '../version.dart';
import 'update_marker.dart';

/// A cached answer of GitHub's release list.
@immutable
class GitHubUpdateCacheEntry {
  /// An answer with its [etag] and [body].
  const GitHubUpdateCacheEntry({required this.etag, required this.body});

  /// The `ETag` GitHub sent with it.
  final String etag;

  /// The list, as GitHub sent it.
  final String body;
}

/// Keeps the last release list per request address, so an unchanged list
/// isn't sent again.
///
/// It saves bandwidth, not quota: without a token GitHub counts a `304`
/// against the limit too, and an app must never ship a token.
abstract interface class GitHubUpdateCache {
  /// The answer kept for [url], or null.
  Future<GitHubUpdateCacheEntry?> load(String url);

  /// Keeps [answer] for [url].
  Future<void> save(String url, GitHubUpdateCacheEntry answer);
}

/// The newest release of `github.com/<owner>/<repo>` for this platform, as
/// an [UpdateManifest].
///
/// The gate stays a notifier: "Update now" opens the release's file (or its
/// page) in the browser. Add `github.com` to `allowedDownloadHosts`.
///
/// - [assets] maps each platform token to a file-name pattern (`*` any
///   text, `?` one character), for example
///   `{'windows': 'MyApp-Setup-*.exe'}`. There are no defaults.
/// - [platform] is the running platform's token: the same one you give
///   `UpdateController`.
/// - The release offered is the **highest version** among the [perPage]
///   most recent ones that has a file for [platform], whatever their order.
///   Drafts, tags that aren't dotted versions (`v1.2.0` and `1.2.0` are;
///   `nightly` isn't) and pre-releases (unless [includePrereleases]) are
///   left out. With a [tagPrefix], only tags starting with it count.
///   Pre-release tags such as `v1.3.0-beta.1` are not dotted versions, so
///   they never count, even with [includePrereleases]: tag a pre-release
///   `v1.3.0` and mark it as a pre-release on GitHub.
/// - When no recent release has a file for [platform], the newest release
///   is offered, optional only, with its page as the link. When [assets]
///   has no pattern for [platform], nothing is offered.
/// - Updates are optional unless the offered release's notes carry an
///   update marker: `<!-- update: {"minimumVersion": "1.2.0"} -->`. Only the
///   offered release's marker counts, only when it has a file for
///   [platform], and one that can't be read forces nobody.
/// - Any failure (offline, rate limited, missing repository, an answer that
///   isn't a JSON list, no answer within [timeout]) gives null, so the gate
///   keeps what it knew.
///
/// GitHub allows 60 requests an hour per address without a token: check
/// every few hours at most (the gate's refresh interval does). After a rate
/// limit, no request is sent until GitHub's `retry-after` or reset time, or
/// for a minute (doubling while it repeats, two hours at most) when it
/// gives none.
class GitHubUpdateSource implements UpdateSource {
  /// The source for [owner]/[repo].
  GitHubUpdateSource({
    required this.owner,
    required this.repo,
    required Map<String, String> assets,
    required this.platform,
    this.perPage = 30,
    this.includePrereleases = false,
    this.tagPrefix,
    this.cache,
    this.userAgent = 'remote_update_gate',
    this.timeout = const Duration(seconds: 20),
    this._client,
    DateTime Function()? clock,
    void Function(String message)? log,
  }) : assets = Map.unmodifiable(assets),
       _clock = clock ?? DateTime.now,
       _log = log ?? _noLog;

  /// The repository's owner.
  final String owner;

  /// The repository.
  final String repo;

  /// File-name patterns per platform token.
  final Map<String, String> assets;

  /// The running platform's token.
  final String platform;

  /// How many recent releases are read (1 to 100).
  final int perPage;

  /// Whether pre-releases may be offered.
  final bool includePrereleases;

  /// When set, only tags starting with it count, and it is removed before
  /// the version is read (`app-v` for `app-v1.2.0`).
  final String? tagPrefix;

  /// Keeps the last list, when set; otherwise it is kept in memory.
  final GitHubUpdateCache? cache;

  /// The `User-Agent` GitHub requires, sent everywhere but the web (where
  /// the browser sends its own).
  final String userAgent;

  /// How long GitHub may take to answer.
  final Duration timeout;

  final http.Client? _client;
  final DateTime Function() _clock;
  final void Function(String message) _log;

  static void _noLog(String message) {}

  // The longest wait a rate limit can impose, and the first one when
  // GitHub gives no time.
  static const _maxWait = Duration(hours: 2);
  static const _firstWait = Duration(minutes: 1);

  // Rate-limited answers in a row, for the growing wait.
  var _strikes = 0;

  GitHubUpdateCacheEntry? _memory;
  DateTime? _waitUntil;

  Uri get _listUrl => Uri.https(
    'api.github.com',
    '/repos/$owner/$repo/releases',
    {'per_page': '${perPage.clamp(1, 100)}'},
  );

  Uri get _releasesPage => Uri.https('github.com', '/$owner/$repo/releases');

  @override
  Future<UpdateManifest?> fetch() async {
    final now = _clock();
    final waitUntil = _waitUntil;
    if (waitUntil != null && now.isBefore(waitUntil)) {
      _log('GitHub: rate limited until $waitUntil');
      return null;
    }
    final url = _listUrl;
    final key = url.toString();
    final client = _client ?? http.Client();
    try {
      // An answer kept by an older version may not parse: it is never
      // revalidated (a 304 would hand it back for good), the list is
      // fetched whole instead.
      final kept = await _load(key);
      final keptReleases = kept == null ? null : _decode(kept.body);
      final cached = keptReleases == null ? null : kept;
      final response = await client
          .get(
            url,
            headers: {
              'Accept': 'application/vnd.github+json',
              'X-GitHub-Api-Version': '2022-11-28',
              if (!kIsWeb) 'User-Agent': userAgent,
              if (cached != null) 'If-None-Match': cached.etag,
            },
          )
          .timeout(timeout);
      if (response.statusCode == 200 || response.statusCode == 304) {
        _strikes = 0;
      }
      if (response.statusCode == 304 && keptReleases != null) {
        return _manifest(keptReleases);
      }
      if (response.statusCode != 200) {
        _noteRateLimit(response, now);
        _log('GitHub answered ${response.statusCode} for $owner/$repo');
        return null;
      }
      // Checked before it is kept: a broken answer kept with its ETag would
      // come back on every 304.
      final releases = _decode(response.body);
      if (releases == null) return null;
      final etag = response.headers['etag'];
      if (etag != null) {
        await _save(
          key,
          GitHubUpdateCacheEntry(etag: etag, body: response.body),
        );
      }
      return _manifest(releases);
    } catch (e) {
      _log('GitHub could not be read: $e');
      return null;
    } finally {
      if (_client == null) client.close();
    }
  }

  Future<GitHubUpdateCacheEntry?> _load(String key) async {
    final store = cache;
    if (store == null) return _memory;
    try {
      return await store.load(key);
    } catch (e) {
      _log('GitHub: reading the kept answer failed: $e');
      return null;
    }
  }

  Future<void> _save(String key, GitHubUpdateCacheEntry answer) async {
    final store = cache;
    if (store == null) {
      _memory = answer;
      return;
    }
    try {
      await store.save(key, answer);
    } catch (e) {
      _log('GitHub: keeping the answer failed: $e');
    }
  }

  void _noteRateLimit(http.Response response, DateTime now) {
    final status = response.statusCode;
    // GitHub answers a rate limit with 403 or 429. A secondary limit may
    // carry neither retry-after nor a zero remaining count, and on a public
    // release list a 403 is almost always a limit: it counts as one.
    if (status != 403 && status != 429) return;
    final headers = response.headers;
    _strikes++;
    final retryAfter = int.tryParse(headers['retry-after'] ?? '');
    final reset = int.tryParse(headers['x-ratelimit-reset'] ?? '');
    var until = retryAfter != null
        ? now.add(Duration(seconds: retryAfter))
        : reset != null && (headers['x-ratelimit-remaining'] ?? '0') == '0'
        ? DateTime.fromMillisecondsSinceEpoch(reset * 1000, isUtc: true)
        : now;
    // No time given, or one already past (a clock ahead of GitHub's, a
    // retry-after of 0): GitHub's advice, a minute, longer each time in a
    // row.
    if (!until.isAfter(now)) {
      until = now.add(_firstWait * (1 << (_strikes - 1).clamp(0, 8)));
    }
    final longest = now.add(_maxWait);
    _waitUntil = until.isAfter(longest) ? longest : until;
  }

  List<Object?>? _decode(String body) {
    try {
      final json = jsonDecode(body);
      if (json is List) return json;
    } on FormatException {
      // Logged below.
    }
    _log('GitHub: the release list is not a JSON list');
    return null;
  }

  UpdateManifest _manifest(List<Object?> json) {
    final pattern = assets[platform];
    if (pattern == null) {
      // Nothing to install on this platform: offer nothing, force nobody.
      _log('GitHub: no file pattern for "$platform"');
      return UpdateManifest(fallbackUrl: _releasesPage.toString());
    }
    final matcher = _glob(pattern);

    _Release? newest;
    _Release? offered;
    for (final raw in json) {
      final release = _release(raw, matcher);
      if (release == null) continue;
      if (newest == null || versionLt(newest.version, release.version)) {
        newest = release;
      }
      if (release.download != null &&
          (offered == null || versionLt(offered.version, release.version))) {
        offered = release;
      }
    }
    final chosen = offered ?? newest;
    if (chosen == null) {
      return UpdateManifest(fallbackUrl: _releasesPage.toString());
    }

    final download = chosen.download;
    final read = UpdateMarker.read(chosen.notes, version: chosen.version);
    // A release without a file for this platform can't be installed here,
    // so its floor never forces anyone.
    final marker = download == null
        ? UpdateMarker(message: read.message)
        : read;
    return UpdateManifest(
      skippableVersion: chosen.version,
      unskippableVersion: marker.minimumVersion ?? '',
      message: marker.message ?? UpdateMarker.strip(chosen.notes),
      downloadUrls: {if (download != null) platform: download},
      fallbackUrl: chosen.page ?? _releasesPage.toString(),
      latestVersion: chosen.version,
    );
  }

  _Release? _release(Object? raw, RegExp matcher) {
    if (raw is! Map || raw['draft'] == true) return null;
    if (raw['prerelease'] == true && !includePrereleases) return null;
    final version = _versionOf(raw['tag_name']);
    if (version == null) return null;
    String? download;
    final rawAssets = raw['assets'];
    if (rawAssets is List) {
      for (final asset in rawAssets) {
        if (asset is! Map) continue;
        final name = asset['name'];
        final address = asset['browser_download_url'];
        if (name is! String || address is! String) continue;
        if (!matcher.hasMatch(name)) continue;
        if (Uri.tryParse(address)?.scheme != 'https') continue;
        download = address;
        break;
      }
    }
    final page = raw['html_url'];
    final notes = raw['body'];
    return _Release(
      version: version,
      download: download,
      page: page is String && Uri.tryParse(page)?.scheme == 'https'
          ? page
          : null,
      notes: notes is String ? notes : null,
    );
  }

  String? _versionOf(Object? tag) {
    if (tag is! String) return null;
    var text = tag.trim();
    final prefix = tagPrefix;
    if (prefix != null && prefix.isNotEmpty) {
      if (!text.startsWith(prefix)) return null;
      text = text.substring(prefix.length);
    }
    if (text.startsWith('v') || text.startsWith('V')) text = text.substring(1);
    return isValidVersion(text) ? text : null;
  }

  static RegExp _glob(String pattern) {
    final out = StringBuffer('^');
    for (final char in pattern.split('')) {
      out.write(switch (char) {
        '*' => '.*',
        '?' => '.',
        _ => RegExp.escape(char),
      });
    }
    out.write(r'$');
    return RegExp(out.toString(), caseSensitive: false);
  }
}

class _Release {
  const _Release({
    required this.version,
    required this.download,
    required this.page,
    required this.notes,
  });

  final String version;
  final String? download;
  final String? page;
  final String? notes;
}

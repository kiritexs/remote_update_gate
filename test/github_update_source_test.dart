import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:remote_update_gate/github.dart';
import 'package:remote_update_gate/remote_update_gate.dart';

Map<String, Object?> _release(
  String tag, {
  List<String> assets = const [],
  bool draft = false,
  bool prerelease = false,
  String body = '',
}) => {
  'tag_name': tag,
  'draft': draft,
  'prerelease': prerelease,
  'html_url': 'https://github.com/o/r/releases/tag/$tag',
  'body': body,
  'assets': [
    for (final name in assets)
      {
        'name': name,
        'browser_download_url':
            'https://github.com/o/r/releases/download/$tag/$name',
      },
  ],
};

const _patterns = {
  'windows': 'App-Setup-*.exe',
  'linux': 'app-*-linux-x64.tar.gz',
};

class _Cache implements GitHubUpdateCache {
  final answers = <String, GitHubUpdateCacheEntry>{};

  @override
  Future<GitHubUpdateCacheEntry?> load(String url) async => answers[url];

  @override
  Future<void> save(String url, GitHubUpdateCacheEntry answer) async =>
      answers[url] = answer;
}

class _BrokenCache implements GitHubUpdateCache {
  @override
  Future<GitHubUpdateCacheEntry?> load(String url) async =>
      throw StateError('disk');

  @override
  Future<void> save(String url, GitHubUpdateCacheEntry answer) async =>
      throw StateError('disk');
}

class _MemStore implements UpdateGateStore {
  String? skipped;
  Map<String, dynamic>? manifest;

  @override
  Future<String?> loadSkippedVersion() async => skipped;
  @override
  Future<void> saveSkippedVersion(String version) async => skipped = version;
  @override
  Future<Map<String, dynamic>?> loadCachedManifest() async => manifest;
  @override
  Future<void> saveCachedManifest(Map<String, dynamic> json) async =>
      manifest = json;
}

void main() {
  late List<http.Request> requests;
  late Future<http.Response> Function(http.Request) answer;
  late DateTime now;

  GitHubUpdateSource source({
    String platform = 'windows',
    bool includePrereleases = false,
    String? tagPrefix,
    GitHubUpdateCache? cache,
    int perPage = 30,
    Duration timeout = const Duration(seconds: 20),
  }) => GitHubUpdateSource(
    owner: 'o',
    repo: 'r',
    assets: _patterns,
    platform: platform,
    includePrereleases: includePrereleases,
    tagPrefix: tagPrefix,
    cache: cache,
    perPage: perPage,
    timeout: timeout,
    clock: () => now,
    client: MockClient((request) {
      requests.add(request);
      return answer(request);
    }),
  );

  void releases(List<Map<String, Object?>> list) =>
      answer = (_) async => http.Response(jsonEncode(list), 200);

  setUp(() {
    requests = [];
    now = DateTime.utc(2026, 11, 29, 12);
    releases([]);
  });

  group('the release offered', () {
    test('the newest with this platform file beats a newer without', () async {
      releases([
        _release('v1.0.2', assets: ['app-1.0.2-linux-x64.tar.gz']),
        _release('v1.0.1', assets: ['App-Setup-1.0.1.exe']),
      ]);

      final windows = (await source().fetch())!;
      final linux = (await source(platform: 'linux').fetch())!;

      expect(windows.latestVersion, '1.0.1');
      expect(windows.skippableVersion, '1.0.1');
      expect(
        windows.downloadUrls['windows'],
        'https://github.com/o/r/releases/download/v1.0.1/App-Setup-1.0.1.exe',
      );
      expect(windows.fallbackUrl, 'https://github.com/o/r/releases/tag/v1.0.1');
      expect(linux.latestVersion, '1.0.2');
    });

    test('the highest version wins whatever the list order', () async {
      releases([
        _release('v1.0.10', assets: ['App-Setup-1.0.10.exe']),
        _release('v1.2.0', assets: ['App-Setup-1.2.0.exe']),
        _release('v1.1.5', assets: ['App-Setup-1.1.5.exe']),
      ]);

      expect((await source().fetch())!.latestVersion, '1.2.0');
    });

    test(
      'drafts and pre-releases are skipped; pre-releases on request',
      () async {
        releases([
          _release('v2.0.0', assets: ['App-Setup-2.0.0.exe'], draft: true),
          _release('v1.5.0', assets: ['App-Setup-1.5.0.exe'], prerelease: true),
          _release('v1.4.0', assets: ['App-Setup-1.4.0.exe']),
        ]);

        expect((await source().fetch())!.latestVersion, '1.4.0');
        expect(
          (await source(includePrereleases: true).fetch())!.latestVersion,
          '1.5.0',
        );
      },
    );

    test(
      'a v prefix is dropped and a tag that is no version skipped',
      () async {
        releases([
          _release('nightly', assets: ['App-Setup-x.exe']),
          _release('1.3', assets: ['App-Setup-1.3.exe']),
          _release('v1.2.0-beta', assets: ['App-Setup-b.exe']),
        ]);

        expect((await source().fetch())!.latestVersion, '1.3');
      },
    );

    test('a tag prefix keeps one app of a shared repository', () async {
      releases([
        _release('tool-v9.0.0', assets: ['App-Setup-9.exe']),
        _release('app-v1.1.0', assets: ['App-Setup-1.1.0.exe']),
        _release('v5.0.0', assets: ['App-Setup-5.exe']),
      ]);

      expect(
        (await source(tagPrefix: 'app-v').fetch())!.latestVersion,
        '1.1.0',
      );
    });

    test('the patterns match whole names, ignoring case', () async {
      releases([
        _release('v1.1.0', assets: ['App-Setup-1.1.0.exe.sig']),
        _release('v1.0.0', assets: ['app-setup-1.0.0.EXE']),
      ]);

      final manifest = (await source().fetch())!;

      expect(manifest.latestVersion, '1.0.0');
    });

    test('with no file for this platform, the newest release page', () async {
      releases([
        _release('v1.1.0', assets: ['app-1.1.0-linux-x64.tar.gz']),
        _release('v1.0.0'),
      ]);

      final manifest = (await source().fetch())!;

      expect(manifest.latestVersion, '1.1.0');
      expect(manifest.downloadUrls, isEmpty);
      expect(
        manifest.urlFor('windows'),
        'https://github.com/o/r/releases/tag/v1.1.0',
      );
    });

    test('an empty list gates nobody and links the releases page', () async {
      final manifest = (await source().fetch())!;

      expect(manifest.skippableVersion, '');
      expect(manifest.unskippableVersion, '');
      expect(manifest.fallbackUrl, 'https://github.com/o/r/releases');
    });

    test('per_page is sent, clamped to 1-100, with a User-Agent', () async {
      await source(perPage: 500).fetch();

      expect(requests.single.url.queryParameters['per_page'], '100');
      // On the web the browser sends its own; the header isn't set.
      expect(
        requests.single.headers['User-Agent'],
        kIsWeb ? isNull : 'remote_update_gate',
      );
    });
  });

  group('the update marker', () {
    test(
      'without one the update is optional and the notes are the message',
      () async {
        releases([
          _release(
            'v1.2.0',
            assets: ['App-Setup-1.2.0.exe'],
            body: '  New reciters.  ',
          ),
        ]);

        final manifest = (await source().fetch())!;

        expect(manifest.unskippableVersion, '');
        expect(manifest.message, 'New reciters.');
      },
    );

    test('its floor forces, its message replaces the notes', () async {
      releases([
        _release(
          'v1.2.0',
          assets: ['App-Setup-1.2.0.exe'],
          body:
              'Notes\n\n<!-- update: {"minimumVersion": "1.1.0", '
              '"message": "Fixes playback."} -->',
        ),
      ]);

      final manifest = (await source().fetch())!;

      expect(manifest.unskippableVersion, '1.1.0');
      expect(manifest.message, 'Fixes playback.');
    });

    test('the marker is removed from notes shown as the message', () async {
      releases([
        _release(
          'v1.2.0',
          assets: ['App-Setup-1.2.0.exe'],
          body: 'Notes\n<!-- update: {"minimumVersion": "1.0.0"} -->',
        ),
      ]);

      expect((await source().fetch())!.message, 'Notes');
    });

    test('only the offered release counts', () async {
      releases([
        _release('v1.3.0', assets: ['App-Setup-1.3.0.exe'], body: 'plain'),
        _release(
          'v1.2.0',
          assets: ['App-Setup-1.2.0.exe'],
          body: '<!-- update: {"minimumVersion": "1.2.0"} -->',
        ),
      ]);

      expect((await source().fetch())!.unskippableVersion, '');
    });

    test('a marker that cannot be read forces nobody', () async {
      for (final marker in [
        '<!-- update: {not json} -->',
        '<!-- update: {"minimumVersion": "one"} -->',
        '<!-- update: {"minimumVersion": 1} -->',
        '<!-- update: {"minimumVersion": "1.3.0"} -->', // above the release
      ]) {
        releases([
          _release(
            'v1.2.0',
            assets: ['App-Setup-1.2.0.exe'],
            body: 'Notes $marker',
          ),
        ]);
        final manifest = (await source().fetch())!;
        expect(manifest.unskippableVersion, '', reason: marker);
        expect(manifest.skippableVersion, '1.2.0', reason: marker);
      }
    });

    test('read and strip on their own', () {
      const notes =
          'A\n<!-- update: {"minimumVersion": "1.0", "message": " Hi "} -->\nB';
      final marker = UpdateMarker.read(notes, version: '1.0');

      expect(marker.minimumVersion, '1.0');
      expect(marker.message, 'Hi');
      expect(UpdateMarker.strip(notes), 'A\n\nB');
      expect(UpdateMarker.read(null, version: '1.0').minimumVersion, isNull);
    });
  });

  group('failures and the rate limit', () {
    test('errors, missing repositories and offline give null', () async {
      for (final status in [403, 404, 429, 500, 502]) {
        answer = (_) async => http.Response('{"message":"no"}', status);
        expect(await source().fetch(), isNull, reason: 'HTTP $status');
      }
      answer = (_) async => throw http.ClientException('offline');
      expect(await source().fetch(), isNull);
      answer = (_) async => http.Response('not json', 200);
      expect(await source().fetch(), isNull);
      answer = (_) async => http.Response('{"a": 1}', 200);
      expect(await source().fetch(), isNull);
    });

    test('a rate limit waits until GitHub reset time', () async {
      final reset = now.add(const Duration(minutes: 20));
      answer = (_) async => http.Response(
        '{"message":"API rate limit exceeded"}',
        403,
        headers: {
          'x-ratelimit-remaining': '0',
          'x-ratelimit-reset': '${reset.millisecondsSinceEpoch ~/ 1000}',
        },
      );
      final gate = source();

      expect(await gate.fetch(), isNull);
      releases([
        _release('v1.0.0', assets: ['App-Setup-1.0.0.exe']),
      ]);
      now = now.add(const Duration(minutes: 19));
      expect(await gate.fetch(), isNull);
      expect(requests, hasLength(1));

      now = now.add(const Duration(minutes: 2));
      expect((await gate.fetch())!.latestVersion, '1.0.0');
      expect(requests, hasLength(2));
    });

    test('a 429 waits for Retry-After, at most two hours', () async {
      answer = (_) async =>
          http.Response('', 429, headers: {'retry-after': '999999'});
      final gate = source();

      await gate.fetch();
      releases([]);
      now = now.add(const Duration(hours: 1, minutes: 59));
      await gate.fetch();
      now = now.add(const Duration(minutes: 2));
      await gate.fetch();

      expect(requests, hasLength(2));
    });

    test('a limit with no time given waits a minute, doubling in a row, '
        'and a good answer starts over', () async {
      // A secondary limit: requests left, no retry-after.
      answer = (_) async =>
          http.Response('', 403, headers: {'x-ratelimit-remaining': '42'});
      final gate = source();

      await gate.fetch(); // waits 1 min
      now = now.add(const Duration(seconds: 59));
      await gate.fetch();
      expect(requests, hasLength(1));

      now = now.add(const Duration(seconds: 2));
      await gate.fetch(); // again: waits 2 min
      now = now.add(const Duration(seconds: 119));
      await gate.fetch();
      expect(requests, hasLength(2));

      now = now.add(const Duration(seconds: 2));
      releases([]);
      await gate.fetch(); // a good answer
      expect(requests, hasLength(3));

      answer = (_) async => http.Response('', 429);
      await gate.fetch(); // back to 1 min
      now = now.add(const Duration(seconds: 61));
      await gate.fetch();
      expect(requests, hasLength(5));
    });

    for (final (name, headers) in [
      // The device's clock runs ahead of GitHub's.
      (
        'a reset already past',
        {'x-ratelimit-remaining': '0', 'x-ratelimit-reset': '1764500000'},
      ),
      ('a retry-after of 0', {'retry-after': '0'}),
    ]) {
      test('$name still waits a minute', () async {
        answer = (_) async => http.Response('', 403, headers: headers);
        final gate = source();

        await gate.fetch();
        now = now.add(const Duration(seconds: 59));
        await gate.fetch();
        expect(requests, hasLength(1));
        now = now.add(const Duration(seconds: 2));
        await gate.fetch();
        expect(requests, hasLength(2));
      });
    }

    test('a kept answer that does not parse is not revalidated', () async {
      final cache = _Cache()
        ..answers['https://api.github.com/repos/o/r/releases?per_page=30'] =
            const GitHubUpdateCacheEntry(etag: '"old"', body: '<html>');
      answer = (request) async {
        expect(request.headers['If-None-Match'], isNull);
        return http.Response(
          jsonEncode([
            _release('v1.2.0', assets: ['App-Setup-1.2.0.exe']),
          ]),
          200,
          headers: {'etag': '"new"'},
        );
      };

      final manifest = await source(cache: cache).fetch();

      expect(manifest!.latestVersion, '1.2.0');
      expect(cache.answers.values.single.etag, '"new"');
    });
  });

  group('the kept answer', () {
    test('a 304 reuses the list, the ETag kept per address', () async {
      final cache = _Cache();
      answer = (_) async => http.Response(
        jsonEncode([
          _release('v1.2.0', assets: ['App-Setup-1.2.0.exe']),
        ]),
        200,
        headers: {'etag': '"abc"'},
      );
      await source(cache: cache).fetch();

      answer = (request) async {
        expect(request.headers['If-None-Match'], '"abc"');
        return http.Response('', 304);
      };
      final again = await source(cache: cache).fetch();

      expect(again!.latestVersion, '1.2.0');
      expect(cache.answers.keys.single, contains('per_page=30'));
    });

    test('without a cache the answer is kept in memory', () async {
      answer = (_) async => http.Response(
        jsonEncode([
          _release('v1.2.0', assets: ['App-Setup-1.2.0.exe']),
        ]),
        200,
        headers: {'etag': '"e1"'},
      );
      final gate = source();
      await gate.fetch();

      answer = (request) async => request.headers['If-None-Match'] == '"e1"'
          ? http.Response('', 304)
          : http.Response('[]', 200);

      expect((await gate.fetch())!.latestVersion, '1.2.0');
    });

    test('a 304 with nothing kept gives null', () async {
      answer = (_) async => http.Response('', 304);

      expect(await source().fetch(), isNull);
    });
  });

  group('with the controller', () {
    UpdateController controller(GitHubUpdateSource source, String current) =>
        UpdateController(
          currentVersion: current,
          platform: 'windows',
          store: _MemStore(),
          source: source,
          allowedDownloadHosts: const {'github.com'},
        );

    test('an older app sees an optional update with the file link', () async {
      releases([
        _release('v1.2.0', assets: ['App-Setup-1.2.0.exe']),
      ]);
      final c = controller(source(), '1.1.0');
      await c.init();
      await c.refresh(force: true);

      expect(c.status, UpdateStatus.optional);
      expect(c.downloadUri.toString(), endsWith('/App-Setup-1.2.0.exe'));
      c.dispose();
    });

    test('below the marker floor the update is forced', () async {
      releases([
        _release(
          'v1.2.0',
          assets: ['App-Setup-1.2.0.exe'],
          body: '<!-- update: {"minimumVersion": "1.1.0"} -->',
        ),
      ]);
      final old = controller(source(), '1.0.9');
      final recent = controller(source(), '1.1.0');
      final current = controller(source(), '1.2.0');
      for (final c in [old, recent, current]) {
        await c.init();
        await c.refresh(force: true);
      }

      expect(old.status, UpdateStatus.forced);
      expect(recent.status, UpdateStatus.optional);
      expect(current.status, UpdateStatus.none);
      for (final c in [old, recent, current]) {
        c.dispose();
      }
    });
  });

  group('found in review', () {
    test('a release without this platform file never forces', () async {
      releases([
        _release(
          'v2.0.0',
          assets: ['app-2.0.0-linux-x64.tar.gz'],
          body: 'Mac and Linux. <!-- update: {"minimumVersion": "2.0.0"} -->',
        ),
      ]);

      final manifest = (await source().fetch())!;

      expect(manifest.skippableVersion, '2.0.0');
      expect(manifest.unskippableVersion, '');
      expect(manifest.message, 'Mac and Linux.');
    });

    test('a platform without a pattern is offered nothing', () async {
      releases([
        _release(
          'v2.0.0',
          assets: ['App-Setup-2.0.0.exe'],
          body: '<!-- update: {"minimumVersion": "2.0.0"} -->',
        ),
      ]);

      final manifest = (await source(platform: 'web').fetch())!;

      expect(manifest.skippableVersion, '');
      expect(manifest.unskippableVersion, '');
    });

    test('an answer that never comes gives null', () async {
      answer = (_) => Completer<http.Response>().future;

      expect(
        await source(timeout: const Duration(milliseconds: 50)).fetch(),
        isNull,
      );
    });

    test('a 403 with Retry-After (the secondary limit) waits', () async {
      answer = (_) async => http.Response(
        '',
        403,
        headers: {'x-ratelimit-remaining': '42', 'retry-after': '60'},
      );
      final gate = source();

      await gate.fetch();
      now = now.add(const Duration(seconds: 59));
      await gate.fetch();
      now = now.add(const Duration(seconds: 2));
      await gate.fetch();

      expect(requests, hasLength(2));
    });

    test('a 429 with only the reset time waits until it', () async {
      final reset = now.add(const Duration(minutes: 5));
      answer = (_) async => http.Response(
        '',
        429,
        headers: {
          'x-ratelimit-reset': '${reset.millisecondsSinceEpoch ~/ 1000}',
        },
      );
      final gate = source();

      await gate.fetch();
      now = now.add(const Duration(minutes: 4));
      await gate.fetch();

      expect(requests, hasLength(1));
    });

    test('a broken answer is never kept', () async {
      final cache = _Cache();
      answer = (_) async =>
          http.Response('not json', 200, headers: {'etag': '"bad"'});

      expect(await source(cache: cache).fetch(), isNull);
      expect(cache.answers, isEmpty);
    });

    test('each list address keeps its own ETag', () async {
      final cache = _Cache();
      answer = (request) async => http.Response(
        '[]',
        200,
        headers: {'etag': '"${request.url.queryParameters['per_page']}"'},
      );

      await source(cache: cache).fetch();
      await source(cache: cache, perPage: 10).fetch();

      expect(cache.answers, hasLength(2));
      expect(cache.answers.values.map((a) => a.etag), {'"30"', '"10"'});
    });

    test('a cache that fails to load or save keeps the answer', () async {
      releases([
        _release('v1.2.0', assets: ['App-Setup-1.2.0.exe']),
      ]);
      final logged = <String>[];
      final manifest = await GitHubUpdateSource(
        owner: 'o',
        repo: 'r',
        assets: _patterns,
        platform: 'windows',
        cache: _BrokenCache(),
        log: logged.add,
        client: MockClient((request) async {
          final response = await answer(request);
          return http.Response(response.body, 200, headers: {'etag': '"e"'});
        }),
      ).fetch();

      expect(manifest!.latestVersion, '1.2.0');
      expect(logged, contains(contains('reading the kept answer failed')));
      expect(logged, contains(contains('keeping the answer failed')));
    });
  });
}

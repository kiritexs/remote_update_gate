# Changelog

## 0.1.1

- `GitHubUpdateSource` (`package:remote_update_gate/github.dart`): the
  gate driven by a repository's GitHub Releases, no server needed. It
  offers the highest version with a file for this platform (your file-name
  patterns), skips drafts and pre-releases, reads an optional tag prefix,
  and links the file or the release page.
- Forced updates from an update marker in the release notes,
  `<!-- update: {"minimumVersion": …, "message": …} -->`; without one,
  updates are optional. A marker that can't be read forces nobody.
- A marker forces nobody when the offered release has no file for this
  platform, and a platform with no file pattern is offered nothing.
- Waits out GitHub's rate limits as its REST guidance asks: `retry-after`,
  else the reset time, else (none given, or one already past) a minute
  doubling while it repeats; keeps the last good answer and its `ETag`
  (`GitHubUpdateCache`), never revalidating one that doesn't parse; gives
  up after `timeout`; fails open.
- A new dependency on `http`, used only by the GitHub source.

## 0.1.0

- First release.
- `UpdateController`: turns your API's update manifest into `none`,
  `optional` or `forced`, with integer build floors and dotted versions.
- `UpdateGate`: the optional card (with "Skip this version") and the
  un-poppable forced block; `deferForced`, `showOptionalOverlay` and
  `cardBuilder` to fit your app.
- An offline latch, so a forced update the app has seen can't be escaped by
  going offline.
- `reportServerFloor` for an `X-Min-Build` floor read off any response.
- Allow-listed download hosts (`allowedDownloadHosts`,
  `setMoreDownloadHosts`); no hosts opens no https link.
- Allow-listed store apps (`allowedStoreAppIds`, `allowAnyStoreLink`): a
  `market://` or `itms-apps://` link opens only an app you list; none opens
  no store link.
- `refresh()` joins a refresh already on its way, and keeps the 6-hour
  throttle for a check that applied a manifest: a failed one is retried
  after `minRetryInterval` (1 minute). `refresh(reconnect: true)`, for the
  network coming back, skips that minute once after a failed attempt, never
  after one that applied a manifest. A `clock` for tests.
- Runs on Android, iOS, Linux, macOS, Windows and the web.

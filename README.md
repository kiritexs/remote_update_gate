# remote_update_gate

Reusable force / optional update gate for Flutter apps, driven by **your own
API** or by **GitHub Releases**. Redirect to a download URL — this package
never downloads or installs a binary.

## When to use it

Choose it when your **own API** decides which versions may run, or when you
release on **GitHub**: sideloaded builds, private distribution, desktop apps,
or any app that needs a kill switch.

- Two **server-controlled version floors** (dotted versions such as `1.4.0`):
  below the recommended one an update can be skipped, below the required one
  it can't.
- A forced update survives going offline: the last manifest is kept and
  applied at start-up before any network call.
- Update links open only on hosts and store apps you allow, so a tampered
  config can't send people elsewhere.
- Your own card and design, reused across apps through two small interfaces.
- No server of your own? `GitHubUpdateSource` reads your repository's
  releases ([GitHub Releases](#github-releases)).

If your update prompts should come from the App Store and Google Play
listings instead, [`upgrader`](https://pub.dev/packages/upgrader) is the
established choice.

## The model

Two layers. The client half is here; the server half is the real lock.

| Layer | Where | Job |
|---|---|---|
| **Server version-gate** | your backend | Reject builds below the required floor; the only tamper-proof enforcement |
| **Client gate** | this package | Custom card, offline latch, hard-block forced UI |

The client **fails open**: a missing/zero config gates nobody. The server is the
fail-closed backstop.

## Plug in three things

```dart
class MyStore implements UpdateGateStore { /* SharedPreferences, etc. */ }
class MySource implements UpdateSource {
  Future<UpdateManifest?> fetch() async => manifestFromMyConfig(await api.config());
}

final controller = UpdateController(
  currentVersion: appVersion,         // package_info_plus
  platform: 'android',                // or ios/macos/windows/linux
  store: MyStore(),
  source: MySource(),
);
await controller.init();              // offline latch — before runApp

// In MaterialApp.builder:
builder: (context, child) => UpdateGate(controller: controller, child: child!),
```

## GitHub Releases

`package:remote_update_gate/github.dart` has a ready-made source for apps
released on GitHub. It reads the repository's public release list (no token,
web included) and turns the newest release into a manifest:

```dart
import 'package:remote_update_gate/github.dart';

final controller = UpdateController(
  currentVersion: appVersion,
  platform: 'windows',
  store: MyStore(),
  source: GitHubUpdateSource(
    owner: 'me',
    repo: 'my_app',
    platform: 'windows',               // the same token as above
    assets: {                          // required: platform -> file name
      'windows': 'MyApp-Setup-*.exe',  // `*` any text, `?` one character
      'macos': 'MyApp-*.dmg',
      'linux': 'my_app-*-linux-x64.tar.gz',
    },
  ),
  allowedDownloadHosts: {'github.com'},
);
```

- **Which release.** The highest version, among the `perPage` (30) most
  recent releases, that has a file matching this platform's pattern,
  compared as versions whatever the list order. So a release made for some
  systems only doesn't hide an older one made for yours. Tags are versions
  with an optional `v` (`v1.2.0`, `1.2`); drafts, other tags and pre-releases
  (unless `includePrereleases`) are left out. A semver pre-release tag such
  as `v1.3.0-beta.1` is not a dotted version, so it never counts: tag a
  pre-release `v1.3.0` and mark it as a pre-release on GitHub.
  `tagPrefix: 'app-v'` keeps one app's releases in a repository that
  releases several. A platform with no pattern in `assets` (the web, say,
  when only desktop files are listed) is offered nothing.
- **The link.** "Update now" opens that file's download link. When no
  recent release has a file for this platform, the newest release is
  offered, optional only, with its page as the link. Add
  `github.com` to `allowedDownloadHosts`; the browser follows GitHub's
  redirect to its file host by itself.
- **Optional by default.** Every newer release is an optional update with
  its notes as the message. To force one, put an update marker anywhere in
  the release notes; GitHub doesn't show HTML comments on the release page:

  ```markdown
  ## What's new
  - Fixes playback.

  <!-- update: {"minimumVersion": "1.2.0", "message": "This fixes a crash at start."} -->
  ```

  Versions below `minimumVersion` must update; `message`, when set, replaces
  the notes on the card. Only the offered release's marker counts, so
  editing its notes changes the policy at once, and a newer release without
  one ends the forced update: copy the marker into the next release's
  notes while the floor should still hold. GitHub caches the release list
  for about a minute, so an edit reaches apps within a minute or so. It forces nobody when it
  can't be read (not JSON, not a version, or above the release's own
  version) or when the release has no file for this platform, so nobody is
  ever blocked by an update they can't install. Force sparingly: for a fix the app can't work without, the way
  Google Play's immediate updates and Sparkle's critical updates are meant.
  The marker isn't signed: changed by someone else, it can only raise a
  prompt or a block whose link still opens on an allowed host.
- **The rate limit.** GitHub allows 60 requests an hour per address without
  a token, and never ship one in an app. The gate checks at most every 6
  hours. A 403 or 429 counts as a limit: the source sends nothing until
  GitHub's `retry-after` or reset time, or, when it gives none (its
  secondary limit) or one already past, for a minute, doubling while it repeats (two hours at
  most), as GitHub's REST guidance asks. Pass a `GitHubUpdateCache` to keep
  the last answer and its `ETag` across launches: an unchanged list isn't
  sent again, which saves bandwidth (GitHub still counts the request). A
  kept answer that doesn't parse is never revalidated.
- **Failures fail open.** Offline, rate limited, a missing repository, an
  answer that isn't a JSON list, or none within `timeout` (20 seconds):
  `fetch()` returns null and the gate keeps what it
  knew, so a forced update already seen still holds offline. Private
  repositories aren't supported.

## Transport wiring (the every-request signal)

Send the version on every request and read the floor off every response, so a
critical update arms on *any* API call — not just when you fetch config:

```dart
// request:  X-App-Build: <currentVersion>          e.g. 1.3.2
// response: X-Min-Build: <requiredVersion>   →  controller.reportServerFloor(floor)
```

## Backend contract

On every response, stamp:

```
X-Min-Build: <required version, e.g. 1.4.0>
```

When the request's `X-App-Build` is below that floor, **also refuse to serve
data** with a structured body your app recognizes, e.g.:

```json
{ "error": "upgrade_required", "min_version": "1.4.0" }
```

That refusal — not the client card — is what actually forces the update. The
card is UX; the server is the lock.

## States

- `none` — up to date (or a skipped optional the user dismissed).
- `optional` — dismissible card; "Skip this version" persists until the server
  raises the recommended floor.
- `forced` — the whole UI is replaced by an un-poppable block. Never skippable.

Pass `UpdateGate.deferForced` (a `ValueListenable<bool>`) to withhold the forced
block briefly — e.g. while an offline video finishes — without clearing the
`forced` status.

`UpdateGate.showOptionalOverlay: false` drops the optional card's modal
altogether, for a host that already surfaces an optional update its own way (a
banner, a settings row). The forced block is unaffected.

`UpdateGate.cardBuilder` replaces the default card with your own, which is how
an app keeps its own design system — and, on a desktop host with a hidden title
bar, how it keeps window buttons on screen: the forced block replaces the whole
app, so whatever draws your window chrome is gone while it is up.

The default card's text is in English only ("Update now", "Update required").
For other languages, draw your own card with `cardBuilder` and take its text
from your app's localizations.

## Restricting update links

`UpdateController(allowedDownloadHosts: {...})` limits which hosts an https
update link may open, subdomains included. A link to any other host is refused,
and the card shows its "repairing" state instead of an "Update now" button, so a
tampered update config can't send users to another site. **No hosts opens no https
link**; pass `allowAnyDownloadHost: true` to open any.

Store links are checked by the app they open, the same way:
`UpdateController(allowedStoreAppIds: {...})` lists the apps a store link may
open, `market://details?id=<package>` by its package name and
`itms-apps://apps.apple.com/app/id<number>` by its number (without `id`). Any
other app is refused, so a tampered config can't send users to a lookalike's
store page. **No ids opens no store link**; pass `allowAnyStoreLink: true` to
open any.

`setMoreDownloadHosts({...})` adds hosts at run time, replacing the ones added
before. Feed it only hosts your app has verified itself (for example from a
list signed with your release key), never straight from the config the link
comes from: a host list that config can change protects nothing.

The default card also shows the destination host under "Update now"
(`UpdateCardData.downloadHost`), so users can see where the button goes.

## Refreshing

`UpdateGate` calls `controller.refresh()` after its first frame and whenever
the app is resumed; call it yourself on other events (the network coming
back, for example). A refresh already on its way is joined, forced or not.
An unforced one is skipped within `minRefreshInterval` (6 hours) of the last
one that applied a manifest, and within `minRetryInterval` (1 minute) of the
last attempt: a check that failed (offline, a server error) comes back a
minute later, not 6 hours later, and a forced gate still waiting for a
download link polls at most once a minute. `refresh(reconnect: true)` (the
network coming back) skips that minute once after a failed attempt, which was
likely made offline; after one that applied a manifest, or a failed early
reconnect, the minute still holds. So a forced gate waiting for a download
link, whose checks succeed, still polls at most once a minute; while checks
fail, each failed one lets one early reconnect through, about twice a
minute at most. Limit how often you pass it. `refresh(force: true)` (a
manual "Check for updates", the 426 kick) is never held off. Pass `clock` to
drive the throttles in tests.

## Platform support

| Android | iOS | Linux | macOS | Windows | Web |
|---|---|---|---|---|---|
| yes | yes | yes | yes | yes | yes |

The package is plain Flutter with no native code of its own; links open
through `url_launcher`, which covers all six. On the web an https link opens
in a new tab; `market://` and `itms-apps://` links only make sense on the
phones whose stores they name, so give each platform its own link in the
manifest. `GitHubUpdateSource` works on all six, the web included (GitHub's
release list allows browsers; the browser sends its own `User-Agent`).

## Installation

```yaml
dependencies:
  remote_update_gate: ^0.1.1
```

The controller opens update links with `url_launcher` (`launchUrl`, in the
external app), so there is nothing to add to the platform projects.

## License

MPL-2.0, © 2026 Kiritex.

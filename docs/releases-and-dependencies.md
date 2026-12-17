# Release and dependency policy

## One release version

`version:` in `app/pubspec.yaml` is authoritative and must match the release tag
being cut. It has the form `X.Y.Z+BUILD`, and the build number must equal
`major * 1_000_000 + minor * 1_000 + patch` (minor and patch below 1000, major
at most 2099); `melody-version` (`tools/build/version.py`) rejects anything
else, and rejects a tag that is not exactly `v<version>`. Every published build
needs a new version, because rebuilding the same version does not create a new
Android version code. `melody-build` (`tools/build/app.py`) passes the version
and build number to `flutter build` explicitly.

1. Change the version line and dependency pins when needed.
2. Refresh lock files (`flutter pub get`, `uv lock` in `worker/` and the root),
   run validation, and review compatibility changes together.
3. Build through `uv run melody-build` from a clean checkout.
4. Tag exactly `v<version>` to run the release workflow. It publishes the GitHub
   release once every platform has built; if one fails, nothing is published.

## Identity

Melody's first releases were built with the Flet framework and shipped as
`com.flet.musicplayer` (Flet's default organization plus the project name).
The application ID, bundle identifier, Android namespace, and Linux
application ID keep that value, and the same signing key must be used, so
installs upgrade in place and keep their data directory. Do not change it.

## Components

| Component | Pinned in | Tested baseline |
| --- | --- | --- |
| Flutter / Dart | CI `FLUTTER_VERSION` | 3.47.7 / 3.13 |
| serious_python | `app/pubspec.yaml` | 6.1.3 |
| Embedded CPython | `tools/build/app.py` `PYTHON_VERSION` | 3.14 |
| Bundled yt-dlp | `worker/pyproject.toml` + `worker/uv.lock` | 2026.11.23, exact |
| Bundled ytmusicapi (and its `requests` stack) | `worker/pyproject.toml` + `worker/uv.lock` | 1.12.4, exact |
| just_audio / audio_session / just_audio_media_kit | `packages/melody_audio/pubspec.yaml` | 0.10.6 / 0.2.4 / 2.1.0, exact |
| media_kit Windows audio / Linux libraries | `packages/melody_audio/pubspec.yaml` | 1.0.9 / 1.2.1, exact |
| flutter_media_session | `packages/melody_audio/pubspec.yaml` | 3.0.9, exact |
| FFmpeg | `tools/build/media.py` `ARCHIVES` | 9.0.1 (binmgr), 9.1 (BtbN, Windows), 8.0 (Android); each by release and SHA-256 |

`app/pubspec.yaml` pins only `serious_python` itself, which accepts any later
compatible platform package (`serious_python_darwin` and the rest). Those must
stay at the pinned version, because the packaging command and the native builds
each carry their own runtime version table: change the pin and the lock together.
`tools/tests/test_build_app.py` fails when they differ.

The worker is packaged with exactly the requirements in `worker/uv.lock`
(`uv export --frozen --no-dev`). Its own source ships as plain Python; its
dependencies are compiled to bytecode.

`flutter_media_session` still includes `<experimental/coroutine>`, which current
MSVC rejects. `app/windows/CMakeLists.txt` defines
`_SILENCE_EXPERIMENTAL_COROUTINE_DEPRECATION_WARNINGS` for all targets; remove
it once the plugin moves to C++20 coroutines.

Native builds also involve Flutter, platform SDKs, and transitive Dart and
native packages; artifacts are not claimed to be bitwise reproducible.

## Runtime package selection

yt-dlp and ytmusicapi are updated the same way, each with its own storage,
state, and session lock. Each `RuntimePackage` in
`worker/src/melody_worker/updater/packages.py` defines the accepted update window, the
archive members a genuine wheel must contain, and the import/API probe:

| Package | Runtime storage | Accepted window | Activated as |
| --- | --- | --- | --- |
| yt-dlp | `runtime/yt-dlp` | `>=2026.8.19,<2030` | the wheel itself on `sys.path` |
| ytmusicapi | `runtime/ytmusicapi` | `>=1.12.3,<2` | an extracted copy of the wheel |

ytmusicapi loads gettext catalogs from files beside its modules, which a
zipped wheel cannot provide, so its verified wheel is extracted next to it.
The extraction records the wheel's SHA-256 and is reused only while every
member still matches the wheel by size and CRC-32; otherwise it is replaced.
The bundled copy has the same constraint on Android, where serious_python
zip-imports site-packages from `sitepackages.zip`: `melody-build` lists it in
`SERIOUS_PYTHON_ANDROID_EXTRACT_PACKAGES` (`ANDROID_EXTRACT_PACKAGES` in
`tools/build/app.py`) so it is unpacked to disk, and the worker reports a
non-zip-safe package that was still imported from an archive as unavailable.
Changing either window requires a reviewed change and regression tests
(extractor/download tests for yt-dlp; search, radio, playlist, and lyrics
mapping for ytmusicapi).

The bundled packages are immutable. Runtime wheels never replace the bundled
distributions. The worker selects each runtime once per launch, before the
package is first imported, and reports the results in its `ready` event. A normal launch is
offline: it re-validates installed wheels and activates `current`, or uses the
bundled package. It holds a session lock for the process lifetime; a second
process that cannot acquire it uses the bundled package without changing the
cache. Any selection failure is a diagnostic, never a startup error.

Settings → Maintenance asks the worker for PyPI metadata on demand. Installing
a newer release records a request in the application store; the next launch
consumes it once and starts the worker with the remote check enabled, so the
download, validation, import probe, and rollback all happen before the first
import. Changing the selected runtime requires a restart.

State schema 2 contains `current`, `previous`, `pending`, and `failed` records;
each wheel record holds version, basename, and SHA-256. `pending.status` is
`downloading` or `validated`. Invalid state never grants trust to directory
contents.

```mermaid
stateDiagram-v2
    [*] --> BundledOrCurrent
    BundledOrCurrent --> Downloading: trusted compatible metadata
    Downloading --> Validated: checksum, archive, metadata, import and API pass
    Validated --> Current: atomic state commit
    Current --> Previous: replacement commits
    Downloading --> Failed: interruption or validation failure
    Current --> Previous: corruption detected at next startup
    Previous --> BundledOrCurrent: previous also invalid
```

Metadata and wheel downloads use HTTPS with size limits, wheel URLs must be on
PyPI's file host, and yanked wheels are rejected. Wheels must match the trusted
SHA-256, pass ZIP integrity and path checks, contain the expected distribution
and version, and satisfy Python and dependency constraints. Inside the embedded
interpreter the import probe runs in-process during startup and cleans up its
temporary imports. Failed validation quarantines that version and checksum;
transient download failures can retry on a later launch.

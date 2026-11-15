# tdlib-android

Reproducible, attested Android builds of [TDLib](https://github.com/tdlib/td), Telegram's official client library,
from a pinned upstream commit. The build follows TDLib's own `example/android` scripts, run inside a pinned Docker
image, with one small visible patch.

This repository holds only the build recipe: a Dockerfile derived from upstream, the pins, one patch, the release
gates, the workflows and license files. It holds no app code and no secrets.

## What it builds

One release per pin, tagged `tdlib-<version>-<short commit>[-rN]`:

| Asset | Contents |
|---|---|
| `tdlib-android-<tag>.zip` | `java/org/drinkless/tdlib/{Client,TdApi}.java`, `jniLibs/<abi>/libtdjni.so` for arm64-v8a, armeabi-v7a and x86_64, `LICENSES/`, `tdlib.lock`, `BUILD-INFO.json`, `gates-<abi>.txt` |
| `tdlib-android-symbols-<tag>.zip` | `<abi>/libtdjni.so.debug`, the native debug symbols |
| `SHA256SUMS` | sha256 of both zips |

Every zip has a Sigstore build-provenance attestation made by the release workflow. The native libraries and the
Java sources always come from the same build of the same commit; assembly fails if `Client.java` or `TdApi.java`
differ between the ABI builds.

## Pins (`tdlib.lock`)

| Pin | Value |
|---|---|
| TDLib | 1.8.70, commit `c8828d50f5eac2fc7089ce1089d7ce9095c61b5e` (the `td` submodule of tdlib/telegram-bot-api) |
| Android NDK | r28c (`28.2.13676358`) |
| Android API level | 26 |
| C++ runtime | `c++_static` |
| Interface | Java |
| ABIs | arm64-v8a, armeabi-v7a, x86_64 |
| OpenSSL | 3.5.9 LTS, release tarball checked by sha256 |
| Base image | `ubuntu:24.04` by digest |
| apt packages | Ubuntu snapshot `20261115T000000Z` |
| Assembly image | `python:3.12-slim` by digest |

`ca-certificates` is the one package installed from the live Ubuntu archive (GPG-signed like every Ubuntu package):
the snapshot service is HTTPS-only and the base image has no CA certificates, so it is needed to reach the snapshot.
Every other apt package comes from the pinned snapshot.

OpenSSL fallback: the build uses OpenSSL 3.5. Only if 3.5 fails to build does the lock switch to OpenSSL 1.1.1w,
with the reason recorded in `tdlib.lock`.

## How it works

1. `Dockerfile` (one build per ABI): pinned image and apt snapshot, shallow fetch of the exact TDLib commit with a
   `git rev-parse HEAD` check, `fetch-sdk.sh` for the NDK, `patches/build-openssl.patch` applied to upstream's
   `build-openssl.sh`, then `build-openssl.sh` and `build-tdlib.sh` for that one ABI at API level 26.
2. `scripts/gates.sh` runs inside the image with the pinned NDK's `llvm-readelf`: every LOAD segment of the 64-bit
   libraries is 16 KB-aligned and GNU_RELRO is compliant, the TDLib commit hash is embedded in `libtdjni.so`, and
   the stripped size is recorded. Any failure stops the build.
3. `scripts/assemble-release.sh` merges the three ABI outputs inside the pinned assembly image and writes the zips
   with `scripts/make-zip.py` (sorted entries, fixed timestamps), so re-assembling the same parts gives the same
   bytes.
4. `.github/workflows/tdlib-build.yml` (manual `workflow_dispatch` only) runs the three ABI builds in parallel,
   assembles, attests and publishes the release. It fails if the release tag already exists.
5. `.github/workflows/upstream-watch.yml` runs weekly and opens an issue when tdlib/telegram-bot-api pins a
   different TDLib commit. It never changes the lock.

## Verify a release

```bash
gh release download tdlib-1.8.70-c8828d5 --repo codaki26/tdlib-android
sha256sum -c SHA256SUMS
gh attestation verify tdlib-android-tdlib-1.8.70-c8828d5.zip --repo codaki26/tdlib-android
```

At run time the library reports its own version and commit through TDLib's synchronous options `version` and
`commit_hash`; they must be `1.8.70` and `c8828d50f5eac2fc7089ce1089d7ce9095c61b5e`.

## How an app consumes it

The release zip is resolved as an Ivy artifact over GitHub Releases, with coordinate
`io.codaki.tdlib:tdlib-android:tdlib-1.8.70-c8828d5`, and pinned by sha256 in the app's Gradle dependency
verification. The app extracts `java/` into its sources and `jniLibs/` into its native libraries; it never compiles
C++.

## Build locally

Needs Docker (BuildKit) and bash. The first run of all three ABIs takes about 60 to 90 minutes; later runs reuse the
Docker build cache.

```bash
scripts/local-build.sh /path/outside/the/repo            # all ABIs from tdlib.lock
scripts/local-build.sh /path/outside/the/repo arm64-v8a  # one ABI (assembly is skipped when ABIs are missing)
```

`BUILD_JOBS` (default 8) caps compiler parallelism; TDLib's large source files need a lot of memory per compiler
process, so lower it if the build is killed for memory. CI uses 4.

## Changing a pin

Every change (a new TDLib commit, NDK, OpenSSL or image digest) goes through a branch and the owner's explicit yes,
and so did the first publish. A change to `tdlib.lock` gets a new `RELEASE_TAG`; rebuilding the same TDLib commit
with other pins uses a `-rN` suffix. Releases are never replaced.

## License

The files in this repository are under the Boost Software License 1.0 (`LICENSE`), like TDLib itself. Third-party
components of the release are listed in `THIRD_PARTY/README.md`.

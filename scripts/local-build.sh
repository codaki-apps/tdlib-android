#!/usr/bin/env bash
# Local build of the release, the same steps as the CI workflow.
#
# Usage: scripts/local-build.sh <out dir> [abi...]
#
# Builds each ABI (default: ABIS from tdlib.lock) with Docker into <out dir>/parts/tdlib-<abi>, then, when every
# ABI of the lock was built, assembles <out dir>/dist inside the pinned ASSEMBLE_IMAGE and writes
# <out dir>/build-results.json. Point <out dir> outside the repository. BUILD_JOBS (default 8) caps compiler
# parallelism. Works from Linux bash and from Git Bash on Windows.
set -euo pipefail

if [ "$#" -lt 1 ]; then
  echo "usage: $0 <out dir> [abi...]" >&2
  exit 2
fi

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_dir=$(dirname "$script_dir")
# shellcheck source=/dev/null
source "$repo_dir/tdlib.lock"

mkdir -p "$1"
out_dir=$(cd "$1" && pwd)
shift
case "$out_dir/" in
  "$repo_dir"/*) echo "local-build: <out dir> must be outside the repository" >&2; exit 2 ;;
esac

if [ "$#" -gt 0 ]; then
  abis=("$@")
else
  read -r -a abis <<< "$ABIS"
fi
build_jobs=${BUILD_JOBS:-8}

# Docker on Windows needs native paths; MSYS must not rewrite the container-side paths.
native_path() {
  if command -v cygpath > /dev/null 2>&1; then cygpath -w "$1"; else printf '%s\n' "$1"; fi
}
export MSYS_NO_PATHCONV=1

started=$(date +%s)
mkdir -p "$out_dir/parts"
build_times=""
for abi in "${abis[@]}"; do
  part="$out_dir/parts/tdlib-$abi"
  rm -rf "$part"
  abi_started=$(date +%s)
  echo "local-build: building $abi (BUILD_JOBS=$build_jobs)"
  docker build --platform linux/amd64 --progress=plain \
    --output "type=local,dest=$(native_path "$part")" \
    --build-arg BASE_IMAGE="$BASE_IMAGE" \
    --build-arg APT_SNAPSHOT="$APT_SNAPSHOT" \
    --build-arg TDLIB_COMMIT="$TDLIB_COMMIT" \
    --build-arg ANDROID_NDK_VERSION="$ANDROID_NDK_VERSION" \
    --build-arg ANDROID_API_LEVEL="$ANDROID_API_LEVEL" \
    --build-arg ANDROID_STL="$ANDROID_STL" \
    --build-arg TDLIB_INTERFACE="$TDLIB_INTERFACE" \
    --build-arg OPENSSL_VERSION="$OPENSSL_VERSION" \
    --build-arg OPENSSL_URL="$OPENSSL_URL" \
    --build-arg OPENSSL_SHA256="$OPENSSL_SHA256" \
    --build-arg OPENSSL_DIR="$OPENSSL_DIR" \
    --build-arg ABI="$abi" \
    --build-arg BUILD_JOBS="$build_jobs" \
    "$(native_path "$repo_dir")"
  build_times="$build_times $abi=$(($(date +%s) - abi_started))"
  echo "local-build: $abi done in $(($(date +%s) - abi_started)) s"
done

lock_abis=$(printf '%s\n' $ABIS | sort | tr '\n' ' ')
built_abis=$(printf '%s\n' "${abis[@]}" | sort | tr '\n' ' ')
if [ "$lock_abis" != "$built_abis" ]; then
  echo "local-build: built [$built_abis], the lock lists [$lock_abis]; skipping assembly"
  exit 0
fi

rm -rf "$out_dir/dist"
assemble_status=0
docker run --rm --name telecast-tdlib-assemble \
  -v "$(native_path "$repo_dir"):/work:ro" -v "$(native_path "$out_dir"):/out" -w /work \
  "$ASSEMBLE_IMAGE" bash scripts/assemble-release.sh /out/parts /out/dist || assemble_status=$?

wall_time_s=$(($(date +%s) - started))

# build-results.json is computed inside the same pinned image, from the parts and dist folders.
docker run --rm -i --name telecast-tdlib-results \
  -v "$(native_path "$out_dir"):/out" \
  -e ABIS="$ABIS" -e OPENSSL_VERSION="$OPENSSL_VERSION" -e RELEASE_TAG="$RELEASE_TAG" \
  -e WALL_TIME_S="$wall_time_s" -e BUILD_TIMES="$build_times" -e ASSEMBLE_STATUS="$assemble_status" \
  "$ASSEMBLE_IMAGE" python3 - <<'PY'
import hashlib
import json
import os
import pathlib
import subprocess

out = pathlib.Path("/out")
abis = os.environ["ABIS"].split()
build_times = dict(item.split("=", 1) for item in os.environ["BUILD_TIMES"].split())
java = "java/org/drinkless/tdlib"


def sha256(path: pathlib.Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


results = []
java_hashes = set()
for abi in abis:
    part = out / "parts" / f"tdlib-{abi}"
    gates_file = part / f"gates-{abi}.txt"
    lines = gates_file.read_text(encoding="utf-8").splitlines() if gates_file.is_file() else []
    passed = "RESULT PASS" in lines and not any(line.startswith("FAIL") for line in lines)
    size = next((int(line.split("=", 1)[1]) for line in lines if line.startswith("INFO stripped_size_bytes=")), None)
    results.append(
        {
            "abi": abi,
            "gates": "PASS" if passed else "FAIL",
            "stripped_size_bytes": size,
            "build_time_s": int(build_times[abi]) if abi in build_times else None,
        }
    )
    client, tdapi = part / java / "Client.java", part / java / "TdApi.java"
    java_hashes.add((sha256(client), sha256(tdapi)) if client.is_file() and tdapi.is_file() else None)

dist = out / "dist"
sums = dist / "SHA256SUMS"
sha256sums_ok = False
zip_sha256 = None
if sums.is_file() and os.environ["ASSEMBLE_STATUS"] == "0":
    sha256sums_ok = subprocess.run(["sha256sum", "-c", "SHA256SUMS"], cwd=dist).returncode == 0
    release_zip = f"tdlib-android-{os.environ['RELEASE_TAG']}.zip"
    for line in sums.read_text(encoding="utf-8").splitlines():
        digest, name = line.split(maxsplit=1)
        if name.lstrip("*") == release_zip:
            zip_sha256 = digest

summary = {
    "abis": results,
    "tdapi_identical": len(java_hashes) == 1 and None not in java_hashes,
    "sha256sums_ok": sha256sums_ok,
    "openssl": os.environ["OPENSSL_VERSION"],
    "zip_sha256": zip_sha256,
    "wall_time_s": int(os.environ["WALL_TIME_S"]),
}
(out / "build-results.json").write_text(json.dumps(summary, indent=2) + "\n", encoding="utf-8")
print(json.dumps(summary, indent=2))
PY

if [ "$assemble_status" -ne 0 ]; then
  echo "local-build: assembly failed (exit $assemble_status)" >&2
  exit "$assemble_status"
fi
echo "local-build: done in ${wall_time_s} s; results in $out_dir/build-results.json"

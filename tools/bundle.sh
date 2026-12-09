#!/bin/bash
# Build the release bundle that Systems deploys: dist/<module>-<version>.tar.gz
# and a matching .sha256. The GitHub release workflow runs this when you push a
# version tag, so you don't normally need to run it yourself.
#
# Usage: tools/bundle.sh [version]
#   version  academic_year.channel.version, e.g. 26.0.1 (testing) or 26.1.0 (live),
#            or pr<N>-<short sha> for a pull request build, e.g. pr1-a6a40d7.
#            Defaults to the tag on the current commit.
#
# The bundle holds bin/, sccvm/<module>.toml, module.env and manifest.json.
# VM images are not in it; they go to LUNA as before. Files are stored in a
# fixed order with fixed owners and timestamps, so the same commit always
# gives the same bundle and checksum.

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VERSION="${1:-}"

if [ -z "$VERSION" ]; then
	VERSION="$(git -C "$ROOT" describe --tags --exact-match 2>/dev/null || true)"
fi
if [ -z "$VERSION" ]; then
	echo "tools/bundle.sh: no version given and the current commit has no tag." >&2
	echo "usage: tools/bundle.sh 26.0.1" >&2
	exit 2
fi
if ! [[ "$VERSION" =~ ^([0-9]{2}\.[0-9]+\.[0-9]+|pr[0-9]+-[0-9a-f]{7,40})$ ]]; then
	echo "tools/bundle.sh: version '$VERSION' should be academic_year.channel.version, e.g. 26.0.1, or pr<N>-<sha>" >&2
	exit 2
fi

# shellcheck source=/dev/null
source "$ROOT/module.env"

DIST="$ROOT/dist"
mkdir -p "$DIST"
NAME="${MODULE_CODE}-${VERSION}"

BUNDLE_VERSION="$VERSION" "$ROOT/tools/check.sh" --manifest "$DIST/manifest.json"

# Commit time for file timestamps, so rebuilding the same commit is byte-identical
EPOCH="$(git -C "$ROOT" log -1 --format=%ct 2>/dev/null || echo 0)"

export ROOT DIST NAME MODULE_CODE EPOCH
python3 -I - <<'PY'
import gzip
import hashlib
import io
import os
import tarfile
from pathlib import Path

root, dist = Path(os.environ["ROOT"]), Path(os.environ["DIST"])
name, code, epoch = os.environ["NAME"], os.environ["MODULE_CODE"], int(os.environ["EPOCH"])

files = sorted(p for p in (root / "bin").iterdir() if p.is_file())
files += [root / "sccvm" / f"{code}.toml", root / "module.env"]
members = [(p.relative_to(root).as_posix(), p) for p in files]
members.append(("manifest.json", dist / "manifest.json"))

buf = io.BytesIO()
with tarfile.open(fileobj=buf, mode="w", format=tarfile.PAX_FORMAT) as tar:
    for arcname, path in members:
        data = path.read_bytes()
        info = tarfile.TarInfo(arcname)
        info.size = len(data)
        info.mtime = epoch
        info.mode = 0o755 if os.access(path, os.X_OK) else 0o644
        info.uid = info.gid = 0
        info.uname = info.gname = "root"
        tar.addfile(info, io.BytesIO(data))

out = dist / f"{name}.tar.gz"
with open(out, "wb") as f, gzip.GzipFile(fileobj=f, mode="wb", mtime=0, filename="") as gz:
    gz.write(buf.getvalue())

digest = hashlib.sha256(out.read_bytes()).hexdigest()
(dist / f"{name}.tar.gz.sha256").write_text(f"{digest}  {out.name}\n")
print(f"\nBundle: dist/{out.name}")
print(f"sha256: {digest}")
PY

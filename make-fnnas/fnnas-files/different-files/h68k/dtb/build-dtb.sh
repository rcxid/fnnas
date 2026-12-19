#!/usr/bin/env bash
#===========================================================================
# Rebuild the HLink-H68K dtb from the Armbian rockchip64-6.18 dts.
#
# Source: https://github.com/armbian/build/blob/main/patch/kernel/archive/rockchip64-6.18/dt/rk3568-hinlink-h68k.dts
# Output: rk3568-hlink-h68k.dtb  (the name in model_database.conf / fdtfile)
#
# Requirements: dtc, clang (or gcc), curl, python3
#   Ubuntu/Debian : sudo apt install -y device-tree-compiler clang curl python3
#   macOS         : brew install dtc   (Xcode Command Line Tools provide clang)
#
# Usage: ./build-dtb.sh [--refresh-dts]
#   --refresh-dts   Re-download the dts from armbian/build instead of using
#                   the rk3568-hinlink-h68k.dts stored next to this script.
#
# The dtb is tied to the Linux 6.18 series. When the fork moves to another
# kernel branch, update KERNEL_TAG and point DTS_URL to the matching
# rockchip64-<series>/dt directory in armbian/build.
#===========================================================================
set -euo pipefail

KERNEL_TAG="v6.18"
DTS_URL="https://raw.githubusercontent.com/armbian/build/main/patch/kernel/archive/rockchip64-6.18/dt/rk3568-hinlink-h68k.dts"
SRC_DTS="rk3568-hinlink-h68k.dts"
OUT_DTB="rk3568-hlink-h68k.dtb"

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
work="$(mktemp -d)"
[[ -n "${KEEP_WORK:-}" ]] || trap 'rm -rf "${work}"' EXIT

for tool in dtc curl python3; do
    command -v "${tool}" >/dev/null || { echo "Missing tool: ${tool}" >&2; exit 1; }
done
if command -v clang >/dev/null; then CPP="clang -E"; elif command -v gcc >/dev/null; then CPP="gcc -E"; else echo "Missing tool: clang or gcc" >&2; exit 1; fi

# 1. Armbian board dts
if [[ "${1:-}" == "--refresh-dts" ]]; then
    echo "[1/3] Downloading dts from armbian/build ..."
    curl -fsSL -o "${here}/${SRC_DTS}" "${DTS_URL}"
fi
[[ -s "${here}/${SRC_DTS}" ]] || { echo "Missing ${here}/${SRC_DTS}, run with --refresh-dts" >&2; exit 1; }

# 2. Kernel dtsi / dt-bindings dependencies, resolved recursively from the dts #includes
echo "[2/3] Resolving ${KERNEL_TAG} dts dependencies ..."
python3 - "${work}" "${here}/${SRC_DTS}" "${KERNEL_TAG}" <<'PY'
import re, sys, time, urllib.request, pathlib, base64, json
work, dts, tag = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2]), sys.argv[3]
BASE = "https://raw.githubusercontent.com/torvalds/linux/" + tag + "/"
DTS_DIR = "arch/arm64/boot/dts/rockchip/"
API = "https://api.github.com/repos/torvalds/linux/contents/"
tree = (work / "tree").resolve()
(tree / "include").mkdir(parents=True, exist_ok=True)
(tree / "dts" / "rockchip").mkdir(parents=True, exist_ok=True)
(tree / "dts" / "rockchip" / dts.name).write_bytes(dts.read_bytes())
inc = re.compile(r'^\s*#include\s+([<"])([^>"]+)[>"]', re.M)
inc_old = re.compile(r'^\s*/include/\s+"([^"]+)"', re.M)

def fetch(url):
    for attempt in range(3):
        try:
            return urllib.request.urlopen(url, timeout=30).read()
        except Exception:
            if attempt == 2:
                raise
            time.sleep(2)

def get_source(rel, kind):
    if kind == "dts":
        name = pathlib.Path(rel).name
        raw, api_path = BASE + DTS_DIR + name, "arch/arm64/boot/dts/rockchip/" + name
    else:
        sub = rel.split("include/", 1)[1]
        raw, api_path = BASE + "include/" + sub, "include/" + sub
    try:
        data = fetch(raw)
        if data:
            return data
    except Exception:
        pass
    # raw may be rate-limited (429); the contents API returns base64 content
    return base64.b64decode(json.loads(fetch(API + api_path + "?ref=" + tag))["content"])

seen, queue = set(), [("dts/rockchip/" + dts.name, "local")]
while queue:
    rel, kind = queue.pop(0)
    if rel in seen:
        continue
    seen.add(rel)
    f = tree / rel
    if kind != "local":
        f.parent.mkdir(parents=True, exist_ok=True)
        payload = get_source(rel, kind)
        f.write_bytes(payload)
        # Some dt-bindings headers are symlinks in the kernel tree; the raw
        # endpoint returns the link target as a single relative path instead
        # of the file content. Resolve it against the include/ tree.
        stripped = payload.strip()
        if b"\n" not in stripped and stripped.startswith(b".") and b" " not in stripped:
            target = (f.parent / stripped.decode()).resolve()
            f.write_bytes(get_source(str(target.relative_to(tree)), "header"))
    text = f.read_text(errors="replace")
    for m in inc.finditer(text):
        d, name = m.group(1), m.group(2)
        if d == "<":
            nrel, nkind = "include/" + name, "header"
        elif rel.startswith("include/"):
            nrel, nkind = str((f.parent / name).relative_to(tree)), "header"
        else:
            nrel, nkind = "dts/rockchip/" + name, "dts"
        if nrel not in seen:
            queue.append((nrel, nkind))
    for m in inc_old.finditer(text):
        nrel = "dts/rockchip/" + m.group(1)
        if nrel not in seen:
            queue.append((nrel, "dts"))
missing = []
for f in tree.rglob("*"):
    if f.is_file():
        for m in inc.finditer(f.read_text(errors="replace")):
            d, name = m.group(1), m.group(2)
            p = (tree / "include" / name) if d == "<" else (f.parent / name)
            if not p.is_file() or p.stat().st_size == 0:
                missing.append(str(p.relative_to(tree)))
print("  dependencies:", len(seen))
if missing:
    print("  missing:", missing, file=sys.stderr)
    sys.exit(1)
PY

# 3. Preprocess (kernel-style cpp flags) and compile
echo "[3/3] Compiling dtb ..."
cd "${work}/tree"
${CPP} -nostdinc -undef -D__DTS__ -x assembler-with-cpp \
    -I include -I dts/rockchip \
    "dts/rockchip/${SRC_DTS}" -o board.pre.dts
dtc -I dts -O dtb -@ -b 0 -o "${here}/${OUT_DTB}" board.pre.dts
dtc -I dtb -O dts "${here}/${OUT_DTB}" > /dev/null   # sanity: dtb round-trips

echo "Done: ${here}/${OUT_DTB}"

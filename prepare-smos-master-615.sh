#!/usr/bin/env bash
# SMOS USB master preparation. Does not reflash, update driver, change wallets,
# reset machine-id/hostname, or restart networking/mining.
set -euo pipefail
CACHE=/opt/smos-custom-miner-cache
if [[ ${EUID} != 0 ]]; then
    echo "Run: sudo bash $0" >&2
    exit 1
fi
SOURCE_DIR=""
if [[ $# == 2 && "$1" == "--source-dir" ]]; then
    SOURCE_DIR="$(realpath -- "$2")"
    [[ -d "$SOURCE_DIR" ]] || { echo "ERROR: Source directory not found."; exit 2; }
elif [[ $# -gt 0 ]]; then
    echo "Usage: sudo bash $0 [--source-dir /path/to/original-releases] (pause miner in SMOS first)" >&2
    exit 2
fi
id miner >/dev/null
for cmd in bash curl sha256sum tar flock python3 findmnt networkctl systemctl nvidia-smi sudo realpath; do
    command -v "$cmd" >/dev/null || { echo "ERROR: Missing $cmd" >&2; exit 1; }
done
echo "=== SMOS MASTER CHECK ==="
findmnt -T /opt
FS="$(findmnt -n -o FSTYPE -T /opt)"
case "$FS" in ext4|ext3|xfs|btrfs) ;; *) echo "ERROR: /opt not on a supported persistent filesystem: $FS"; exit 1;; esac
DRIVER="$(nvidia-smi --query-gpu=driver_version --format=csv,noheader | sort -u)"
echo "NVIDIA driver: $DRIVER"
[[ "$DRIVER" == "615.71.09" ]] || { echo "ERROR: This master expects driver 615.71.09. Driver unchanged."; exit 1; }
[[ -f /opt/smos-custom-api/router.sh ]] || { echo "ERROR: Existing API router missing; install API V6 first."; exit 1; }
bash -n /opt/smos-custom-api/router.sh
for name in hooxpu peakminer suprminer; do
    grep -qi "$name" /opt/smos-custom-api/router.sh || { echo "ERROR: API router missing $name support; verify API V6."; exit 1; }
done
echo "Existing API router has all 3 miner routes (not changing API)."
systemctl is-active --quiet systemd-networkd || { echo "ERROR: systemd-networkd is not active."; exit 1; }
IFACE=eth0
NETFILE="$(LC_ALL=C networkctl status "$IFACE" --no-pager | sed -n 's/.*Network File: *//p' | head -n1)"
[[ "$NETFILE" == /*.network && -f "$NETFILE" ]] || { echo "ERROR: No active eth0 .network file found."; exit 1; }
NAME="$(basename -- "$NETFILE")"
[[ "$NAME" =~ ^[A-Za-z0-9_.-]+\.network$ ]] || { echo "ERROR: Invalid network file name."; exit 1; }
[[ ! -L "$CACHE" ]] || { echo "ERROR: Cache root is a symlink."; exit 1; }
install -d -m 0755 -o miner -g "$(id -gn miner)" "$CACHE"
sudo -u miner test -w "$CACHE"
DIR="/etc/systemd/network/$NAME.d"
install -d -m 0755 "$DIR"
DROP="$DIR/99-clone-dhcp-mac.conf"
WORK="$(mktemp -d /tmp/smos-master.XXXXXXXX)"
chmod 0755 "$WORK"
trap 'rm -rf -- "$WORK"' EXIT
printf '[DHCPv4]\nClientIdentifier=mac\n' > "$WORK/dhcp.conf"
if [[ -f "$DROP" ]] && ! cmp -s "$DROP" "$WORK/dhcp.conf"; then
    cp -an -- "$DROP" "$DROP.pre-master-backup"
fi
install -m 0644 "$WORK/dhcp.conf" "$DROP"
echo "DHCP client identifier set to MAC (applies on reboot, no network restart now)."
networkctl status "$IFACE" --no-pager | grep -Ei 'HW Address|DHCP4 Client ID' || true
echo "=== CACHE DISK ==="
findmnt -T "$CACHE"
df -h "$CACHE"
# Install helper for future cache wrappers. It runs as miner, not root.
cat > "$WORK/smos-cache-prune" <<'PY_PRUNE'
#!/usr/bin/env python3
"""Call as the miner user, ONLY after the new runtime passed its pinned checksums."""
import fcntl
import os
from pathlib import Path
import re
import shutil
import sys

ROOT = Path("/opt/smos-custom-miner-cache")
FAMILIES = {"hooxpu": ("hooXpu", ".hooxpu-download.lock"),
            "peakminer": ("peakminer", ".peakminer-download.lock"),
            "suprminer": ("miner", None)}
MARK = ".smos-cache-verified"
VERS = re.compile(r"^(\d+)\.(\d+)\.(\d+)(?:rc(\d+))?$", re.I)

def version_key(v):
    m = VERS.fullmatch(v)
    if not m:
        raise ValueError(v)
    return (*map(int, m.groups()[:3]), m[4] is None, int(m[4] or 0))

def active(runtime):
    target = str(runtime)
    label = runtime.name.lower()
    for entry in Path("/proc").iterdir():
        if not entry.name.isdigit() or entry.name == str(os.getpid()):
            continue
        try:
            # Include executable, cwd and command line, protecting starting wrappers.
            args = (entry / "cmdline").read_bytes().replace(b"\0", b" ").decode(errors="replace").lower()
            if label in args:
                return True
            comm = (entry / "comm").read_text().strip().lower()
            for field in ("exe", "cwd"):
                try:
                    dest = os.readlink(entry / field)
                    if dest == target or dest.startswith(target + "/"):
                        return True
                except PermissionError:
                    # If an inaccessible process looks like a miner, don't guess.
                    if any(n in comm for n in ("miner", "hooxpu")):
                        return True
                except (FileNotFoundError, ProcessLookupError):
                    pass
        except PermissionError:
            try:
                if any(n in (entry / "comm").read_text().lower() for n in ("miner", "hooxpu")):
                    return True
            except OSError:
                pass
        except (FileNotFoundError, ProcessLookupError):
            pass
    return False

def lock(path):
    fd = os.open(path, os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o644)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        return fd
    except BlockingIOError:
        os.close(fd)
        return None

def regular(p):
    return p.is_file() and not p.is_symlink()

def main():
    if len(sys.argv) != 4 or sys.argv[1] != "--verified":
        sys.exit("Usage: smos-cache-prune --verified {hooxpu|peakminer|suprminer} VERSION")
    if os.geteuid() == 0:
        sys.exit("Run as miner, not root")
    family, version = sys.argv[2:]
    if family not in FAMILIES or not VERS.fullmatch(version):
        sys.exit("Invalid family/version")
    if ROOT.is_symlink() or not ROOT.is_dir():
        sys.exit("Invalid cache root")
    executable, shared_lock = FAMILIES[family]
    current = ROOT / f"{family}-{version}"
    if current.is_symlink() or not current.is_dir() or not regular(current / executable) or not os.access(current / executable, os.X_OK):
        sys.exit("Verified runtime missing")
    # Existing launchers lock downloads per family (Suprminer per version).
    fd = lock(ROOT / (shared_lock or f".suprminer-{version}.lock"))
    if fd is None:
        print("Cache prune skipped: downloader busy")
        return
    try:
        marker = current / MARK
        if marker.is_symlink():
            sys.exit("Unexpected marker symlink")
        # Caller's contract: this marker is written only after pinned hash validation.
        marker.write_text(f"{family} {version}\n")
        candidates = []
        for p in ROOT.iterdir():
            prefix = family + "-"
            if not p.name.startswith(prefix) or not p.is_dir() or p.is_symlink():
                continue
            v = p.name[len(prefix):]
            if not VERS.fullmatch(v) or not regular(p / MARK) or not regular(p / executable):
                continue
            if (p / MARK).read_text().strip() != f"{family} {v}":
                continue
            candidates.append((version_key(v), v, p))
        candidates.sort(reverse=True)
        survivors = {v for _, v, _ in candidates[:2]} | {version}
        for _, v, p in candidates:
            if v in survivors:
                continue
            candidate_fd = None
            if not shared_lock:
                candidate_fd = lock(ROOT / f".suprminer-{v}.lock")
                if candidate_fd is None:
                    print("Keeping busy cache:", p)
                    continue
            try:
                if active(p):
                    print("Keeping active or uncertain cache:", p)
                    continue
                # Only registered, version-named runtime directories of this family.
                shutil.rmtree(p)
                print("Removed old verified cache:", p)
                if family == "suprminer":
                    archive = ROOT / f"suprminer-{v}-linux-x86_64.tar.gz"
                    if regular(archive):
                        archive.unlink()
            finally:
                if candidate_fd is not None:
                    os.close(candidate_fd)
        print("Cache retention ready:", family, version)
    finally:
        os.close(fd)

if __name__ == "__main__":
    main()
PY_PRUNE
install -m 0755 -o root -g root "$WORK/smos-cache-prune" /usr/local/bin/smos-cache-prune
echo "=== VERIFY/PRELOAD MINERS ==="
cat > "$WORK/hooxpu" <<'PRELOAD_0'
#!/usr/bin/env bash
# HooXpu 2.2.5 for SMOS: versioned persistent disk cache, outside miner RAM directory.
set -euo pipefail
umask 022
CACHE_ROOT="/opt/smos-custom-miner-cache"
if ! mkdir -p -- "$CACHE_ROOT"; then
    echo "ERROR: Cannot create persistent cache at $CACHE_ROOT (check disk mount and SMOS service permissions)." >&2
    exit 1
fi
URL='https://hooxpu.foztor.net/hooXpu-2.2.5.tar.gz'
SHA='588765e31c190f55905c69ae70920c65a1e1103b5e7310c3e6e8eb9fcda1285c'
RUNTIME="$CACHE_ROOT/hooxpu-2.2.5"
verify_runtime_files() {
    (cd -- "$1" && sha256sum --status -c <<'SHA256_MANIFEST'
055f0962f37743d8524520f7a33dffba8f22af06295ce25917f9682da0e23572  fatbins/hoo_gpu_sm120a.cubin
12053c3c2a2626defbd1b1086d1f4b3222826bfdd02c58979de115f833fd387c  lib/hoo_b3_skylake_avx512.so
17ce1b4365ba8a0272773d626be64a6c0cf7556c1bb2682db617ab1858654d7e  fatbins/hoo_gpu_sm80.cubin
1b95e548874a0f5488ab802ec766881f66492577672dc180d54471e2c30c2f71  lib/hoo_b3_zen3.so
27555be009a156de2a409e7f2de8993d7ced986d584dc3fe16c53296c7bba66f  fatbins/hoo_gpu_sm60.cubin
281b15019b48655694b632083ce0991af5336bf1032d556b06fed9e74945fb7d  lib/hoo_b3_haswell.so
2900e17ca6bd8d7e311f49214ee66942db2b7806de328956747337e997c606e9  fatbins/hoo_gpu_sm89.cubin
399a9fc057edb4c03561a66fd28aa79bae29f4bb59cd45263998c0baff52bbf1  fatbins/hoo_gpu_sm120.cubin
488798419e22ee0033e46f3a4b53ae686bdd8e3e487e1e08f1135bf77b147631  lib/hoo_b3_alderlake.so
4d3c914caab9e54652531e3a202b1df23c50a40abbd443b08fe0ecacbb8ead17  fatbins/hoo_gpu_sm87.cubin
54fbd9ea6b9ae502402effa50d438302cf8bdc046fd0a6b1c5132e925b10f46c  hooXpu.dat
6cbd673d9d98b2d85abae9f1a27941083ed3baff4f63caa0cf02fe8b253ff9ea  fatbins/hoo_gpu_sm90a.cubin
6df42dfb554da67171391e60e4aa9acad02646c189a0281bf49f704bddd5def2  fatbins/hoo_gpu_sm61.cubin
79b7e7c2877dcd308359ed4cf0d18f7c8191c8fb1f06dc2bfa16d56e5b6bba25  fatbins/hoo_gpu_sm90.cubin
885ff439a7e7ef92ad1e1e342339cc0e297156bd3acc523f62e9d1d39def7a8e  lib/hoo_solver.so
8c2e1a2d873b748595f8d91ab77146aa987d06f5686e090e1c5a3b42ba9fefd6  lib/hoo_b3_skylake.so
8d46a48f6d08821f37c51b4c1e9e86bf55d9c8483edf8b47e5fb2d352aa08de4  fatbins/hoo_gpu_sm62.cubin
9a91ec5456cdbde155b8da8db2f2363d0b2a357be8401785df4459cba782dd3c  hooXpu
9c4077190cd999e9855880ae90f862d0b5fa2ec8d77e70d8fbf8f623910716c8  lib/hoo_b3_generic.so
a064df570e900091f9209efa3c4abbd94fc4aede04dcb1601a4792a8faa38f3f  lib/hoo_b3_zen2.so
b5612851f27f58798644f456162e8d97ae41bab0f915de6050d60800c88a8408  fatbins/hoo_gpu_sm121.cubin
bc1854412eed358b2060ba46dfd7f0d15c5c1236386f2349127166230c29f966  fatbins/hoo_gpu_sm101a.cubin
c51e2ece2f587ea5ee8100d817cb2394a17ab88a20826176f01488d08cb6e13b  fatbins/hoo_gpu_sm86.cubin
cc5e83eab696ff52c15fa33bf9429de152ec765130bd9f4809f692157ce50696  fatbins/hoo_gpu_sm52.cubin
e238ca04a84dbc043184692ca9cd523b5ccd04b3d45a205ff4328a877585d8fc  fatbins/hoo_gpu_sm103.cubin
e61d49db58bb31b4a38e0217185d9347463400967324d56a415220d19bbc4e8e  fatbins/hoo_gpu_sm75.cubin
ee94943d7797da1555f0836dce9d733b2883e89925fcf9c848a64073a5a86d4c  lib/hoo_b3_zen4.so
ee94943d7797da1555f0836dce9d733b2883e89925fcf9c848a64073a5a86d4c  lib/hoo_b3_zen5.so
ef5472e43074edd137b1c7a334a6cf4c12ca4b358ed29145926dff8d2fcab4de  fatbins/hoo_gpu_sm101.cubin
f4a67dc4ccb23da1cebe2a43dfea9b466b85785ff0a7ba83f61fac7bdbcdeb47  fatbins/hoo_gpu_sm70.cubin
f750f3b84fa8ce17e2a161fca810e6025d61d14714cab64aa84ae66c4fdab86b  fatbins/hoo_gpu_sm100.cubin
SHA256_MANIFEST
    )
}
valid_runtime() {
    [[ -x "$RUNTIME/hooXpu" && -f "$RUNTIME/hooXpu.dat" &&
       -d "$RUNTIME/lib" && -d "$RUNTIME/fatbins" &&
       -f "$RUNTIME/.archive-sha256" ]] &&
    [[ "$(cat "$RUNTIME/.archive-sha256")" == "$SHA" ]] &&
    verify_runtime_files "$RUNTIME"
}
exec 9>"$CACHE_ROOT/.hooxpu-download.lock"
flock -x 9
if ! valid_runtime; then
    WORK="$(mktemp -d "$CACHE_ROOT/.download.XXXXXXXX")"
    trap 'rm -rf -- "$WORK"' EXIT
    echo "Downloading HooXpu 2.2.5 from the developer..."
    if [[ -n "${SMOS_SOURCE_DIR:-}" && -f "$SMOS_SOURCE_DIR/hooXpu-2.2.5.tar.gz" ]]; then
        echo "Using local source: hooXpu-2.2.5.tar.gz"
        cp -- "$SMOS_SOURCE_DIR/hooXpu-2.2.5.tar.gz" "$WORK/miner.tar.gz"
    else
    curl -fL --retry 3 --connect-timeout 20 --max-time 1200 "$URL" -o "$WORK/miner.tar.gz"
    fi
    printf '%s  %s\n' "$SHA" "$WORK/miner.tar.gz" | sha256sum -c -
    tar --no-same-owner -xzf "$WORK/miner.tar.gz" -C "$WORK"
    [[ -x "$WORK/hooXpu/hooXpu" && -f "$WORK/hooXpu/hooXpu.dat" &&
       -d "$WORK/hooXpu/lib" && -d "$WORK/hooXpu/fatbins" ]]
    verify_runtime_files "$WORK/hooXpu"
    printf '%s\n' "$SHA" > "$WORK/hooXpu/.archive-sha256"
    if [[ -e "$RUNTIME" || -L "$RUNTIME" ]]; then
        mv -T -- "$RUNTIME" "$WORK/previous-runtime"
    fi
    mv -T -- "$WORK/hooXpu" "$RUNTIME"
    rm -rf -- "$WORK"
    trap - EXIT
    echo "HooXpu 2.2.5 saved to persistent cache: $RUNTIME"
else
    echo "Using cached HooXpu 2.2.5: $RUNTIME (no download)"
fi
flock -u 9
exec 9>&-
cd "$RUNTIME"
echo "Preload completed; no miner process started."
exit 0

PRELOAD_0
 chmod 0755 "$WORK/hooxpu"
sudo -u miner env SMOS_SOURCE_DIR="$SOURCE_DIR" /bin/bash "$WORK/hooxpu"
sudo -u miner /usr/local/bin/smos-cache-prune --verified hooxpu 2.2.5
cat > "$WORK/peakminer" <<'PRELOAD_1'
#!/usr/bin/env bash
# PeakMiner 2.23.0rc1 for SMOS: versioned persistent disk cache, outside miner RAM directory.
set -euo pipefail
umask 022
CACHE_ROOT="/opt/smos-custom-miner-cache"
if ! mkdir -p -- "$CACHE_ROOT"; then
    echo "ERROR: Cannot create persistent cache at $CACHE_ROOT (check disk mount and SMOS service permissions)." >&2
    exit 1
fi
URL='https://github.com/peakminer/peakminer/releases/download/v2.23.0rc1/peakminer-2.23.0rc1-linux-x86_64'
SHA='922a480dca4919c16ab5569b7427309f82eff0f4bc56c1f5072ef78f4636453c'
RUNTIME="$CACHE_ROOT/peakminer-2.23.0rc1"
BIN="$RUNTIME/peakminer"
mkdir -p -- "$RUNTIME"
exec 9>"$CACHE_ROOT/.peakminer-download.lock"
flock -x 9
valid_binary() {
    [[ -f "$BIN" && -x "$BIN" && ! -L "$BIN" ]] &&
        printf '%s  %s\n' "$SHA" "$BIN" | sha256sum --status -c -
}
if ! valid_binary; then
    WORK="$(mktemp -d "$RUNTIME/.download.XXXXXXXX")"
    trap 'rm -rf -- "$WORK"' EXIT
    echo 'Downloading PeakMiner 2.23.0rc1 from the official GitHub release...'
    if [[ -n "${SMOS_SOURCE_DIR:-}" && -f "$SMOS_SOURCE_DIR/peakminer-2.23.0rc1-linux-x86_64" ]]; then
        echo "Using local source: peakminer-2.23.0rc1-linux-x86_64"
        cp -- "$SMOS_SOURCE_DIR/peakminer-2.23.0rc1-linux-x86_64" "$WORK/peakminer"
    else
    curl -fL --retry 3 --connect-timeout 20 --max-time 1200 "$URL" -o "$WORK/peakminer"
    fi
    printf '%s  %s\n' "$SHA" "$WORK/peakminer" | sha256sum -c -
    chmod 0755 "$WORK/peakminer"
    mv -fT -- "$WORK/peakminer" "$BIN"
    rm -rf -- "$WORK"
    trap - EXIT
    echo "PeakMiner 2.23.0rc1 saved to persistent cache: $RUNTIME"
else
    echo "Using cached PeakMiner 2.23.0rc1: $RUNTIME (no download)"
fi
flock -u 9
exec 9>&-
cd -- "$RUNTIME"
echo "Preload completed; no miner process started."
exit 0

PRELOAD_1
 chmod 0755 "$WORK/peakminer"
sudo -u miner env SMOS_SOURCE_DIR="$SOURCE_DIR" /bin/bash "$WORK/peakminer"
sudo -u miner /usr/local/bin/smos-cache-prune --verified peakminer 2.23.0rc1
cat > "$WORK/suprminer" <<'PRELOAD_2'
#!/usr/bin/env bash
# SMOS custom miner launcher. Original Suprminer v1.9.111 NVIDIA Linux release.
# Keep the verified archive and extracted runtime on persistent disk.
set -euo pipefail
umask 022
CACHE_ROOT="/opt/smos-custom-miner-cache"
VERSION="1.9.111"
ARCHIVE_NAME="suprminer-1.9.111-linux-x86_64.tar.gz"
URL="https://github.com/ocminer/suprminer/releases/download/v1.9.111/suprminer-1.9.111-linux-x86_64.tar.gz"
ARCHIVE_SHA="4c4e80953a86c10effb62c3777ef361c29512905ddc64d661ae69de9afac339c"
MINER_SHA="cb6ad7fa6257c9710708ebb40e85d2a54cae9be3118987e8190be3d8260050d1"
PROVER_SHA="841191a92314713b15d095513363691cbc37136c10e5747dcd23b53a355cd789"
ARCHIVE="$CACHE_ROOT/$ARCHIVE_NAME"
RUNTIME="$CACHE_ROOT/suprminer-$VERSION"
if ! mkdir -p -- "$CACHE_ROOT"; then
    echo "ERROR: Cannot create $CACHE_ROOT. Check SMOS service permissions and the disk mount." >&2
    exit 1
fi

verify_file() {
    [[ -f "$1" && ! -L "$1" ]] &&
        printf '%s  %s\n' "$2" "$1" | sha256sum --status -c -
}

valid_runtime() {
    [[ -d "$1" && ! -L "$1" &&
       -x "$1/miner" && -x "$1/suprminer-prl-nock-prover" ]] &&
    verify_file "$1/miner" "$MINER_SHA" &&
    verify_file "$1/suprminer-prl-nock-prover" "$PROVER_SHA"
}

# Serialize extraction/download so parallel starts cannot publish partial files.
exec 9>"$CACHE_ROOT/.suprminer-$VERSION.lock"
flock -x 9
if [[ -d "$RUNTIME" ]]; then
    echo "Checking cached Suprminer $VERSION..."
fi
if valid_runtime "$RUNTIME"; then
    echo "Using cached Suprminer $VERSION: $RUNTIME (no download)"
else
    WORK="$(mktemp -d "$CACHE_ROOT/.suprminer-$VERSION.XXXXXXXX")"
    trap 'rm -rf -- "$WORK"' EXIT
    if verify_file "$ARCHIVE" "$ARCHIVE_SHA"; then
        echo "Restoring Suprminer $VERSION from local archive (no download)"
    else
        echo "Downloading Suprminer $VERSION from the official GitHub release..."
        if [[ -n "${SMOS_SOURCE_DIR:-}" && -f "$SMOS_SOURCE_DIR/suprminer-1.9.111-linux-x86_64.tar.gz" ]]; then
            echo "Using local source: suprminer-1.9.111-linux-x86_64.tar.gz"
            cp -- "$SMOS_SOURCE_DIR/suprminer-1.9.111-linux-x86_64.tar.gz" "$WORK/$ARCHIVE_NAME"
        else
        curl -fL --retry 3 --connect-timeout 20 --max-time 1200 "$URL" -o "$WORK/$ARCHIVE_NAME"
        fi
        if ! verify_file "$WORK/$ARCHIVE_NAME" "$ARCHIVE_SHA"; then
            echo "ERROR: Suprminer download SHA256 mismatch; not executing it." >&2
            exit 1
        fi
        mv -fT -- "$WORK/$ARCHIVE_NAME" "$ARCHIVE"
    fi
    tar --no-same-owner -xzf "$ARCHIVE" -C "$WORK"
    EXTRACTED="$WORK/suprminer-$VERSION"
    # Match SMOS's expected 'miner' executable name; binary contents unchanged.
    mv -- "$EXTRACTED/suprminer-neptune" "$EXTRACTED/miner"
    if ! valid_runtime "$EXTRACTED"; then
        echo "ERROR: Extracted Suprminer runtime failed integrity check." >&2
        exit 1
    fi
    if [[ -e "$RUNTIME" || -L "$RUNTIME" ]]; then
        # Keep an existing runtime's other files (e.g. tuning data) when repairing.
        if [[ -d "$RUNTIME" && ! -L "$RUNTIME" ]]; then
            mv -fT -- "$EXTRACTED/miner" "$RUNTIME/miner"
            mv -fT -- "$EXTRACTED/suprminer-prl-nock-prover" "$RUNTIME/suprminer-prl-nock-prover"
        else
            mv -T -- "$RUNTIME" "$WORK/previous-runtime"
            mv -T -- "$EXTRACTED" "$RUNTIME"
        fi
    else
        mv -T -- "$EXTRACTED" "$RUNTIME"
    fi
    rm -rf -- "$WORK"
    trap - EXIT
    echo "Suprminer $VERSION saved to persistent cache: $RUNTIME"
fi
flock -u 9
exec 9>&-
cd -- "$RUNTIME"
echo "Preload completed; no miner process started."
exit 0

PRELOAD_2
 chmod 0755 "$WORK/suprminer"
sudo -u miner env SMOS_SOURCE_DIR="$SOURCE_DIR" /bin/bash "$WORK/suprminer"
sudo -u miner /usr/local/bin/smos-cache-prune --verified suprminer 1.9.111
echo "=== FINAL CHECK ==="
du -sh "$CACHE"/* 2>/dev/null || true
df -h /
sync
echo "MASTER PREPARE OK"
echo "Do not clone a running USB. Reboot once, verify MAC-based DHCP, cache hits, API, and mining; then shut down normally."

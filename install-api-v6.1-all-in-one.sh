#!/bin/bash
# SMOS Custom API v6.1 + persistent hook auto-repair (all-in-one).
set -euo pipefail
umask 022
if [[ "${EUID}" != 0 ]]; then
  echo "Run: sudo bash $0" >&2
  exit 1
fi
DIR=/opt/smos-custom-api
STATS=/root/utils/stats_rig.sh
OFFICIAL=/root/utils/miner_api.sh
[[ -f "$STATS" && -f "$OFFICIAL" && -f /root/config.txt ]] || {
  echo "Not a supported SMOS installation: required files missing." >&2
  exit 1
}
for cmd in bash python3 jq curl install mktemp systemctl; do
  command -v "$cmd" >/dev/null || { echo "Missing dependency: $cmd" >&2; exit 1; }
done
[[ ! -L "$DIR" && ! -L "$STATS" ]] || { echo "Unexpected symbolic link." >&2; exit 1; }
install -d -m 755 "$DIR"
WORK=$(mktemp -d "$DIR/.install.XXXXXXXX")
STAGE=$(mktemp -p "$(dirname "$STATS")" .stats_rig.XXXXXXXX)
BACKUP=""
COMMITTED=0
CHANGED=0
cleanup() {
  rc=$?
  trap - EXIT
  if [[ "$CHANGED" == 1 && "$COMMITTED" == 0 ]]; then
    echo "Install failed; restoring previous files from $BACKUP" >&2
    for name in router.sh opencl-gpu-map.py; do
      if [[ -f "$BACKUP/$name" ]]; then
        cp -a "$BACKUP/$name" "$WORK/restore-$name" && mv -f "$WORK/restore-$name" "$DIR/$name" || echo "Restore failed: $name" >&2
      else
        rm -f "$DIR/$name"
      fi
    done
    if [[ -f "$BACKUP/stats_rig.sh" ]]; then
      cp -a "$BACKUP/stats_rig.sh" "$STAGE" && mv -f "$STAGE" "$STATS" || echo "Restore failed: $STATS" >&2
    fi
  fi
  rm -rf "$WORK"
  rm -f "$STAGE"
  exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
cat > "$WORK/router.sh" <<'ROUTER_V6_EOF'
#!/bin/bash
# SMOS custom API router v6.1 (INVminer TRAI)
source /root/config.txt
INPUT=$(cat)
case "${MINER_OPTIONS,,}" in
  *invminer*)
    # INVminer v2.3.0.22 native HTTP API: /stats, published display_work_rate in H/s.
    # TRAI only; other coins retain the original SMOS fallback.
    if [[ ! " ${MINER_OPTIONS,,} " =~ [[:space:]](--coin|-a)([[:space:]]+|=)(trai|tenrai|tenq)[[:space:]] ]]; then
      printf '%s\n' "$INPUT" | bash /root/utils/miner_api.sh
      exit
    fi
    DATA=$(curl -fsS --max-time 3 'http://127.0.0.1:4068/stats') || { echo '{}'; exit; }
    python3 - "$DATA" <<'INV_PY'
import json, math, re, sys

def rate(x):
    if type(x) not in (int, float) or not math.isfinite(x) or x < 0:
        raise ValueError("invalid work rate")
    return str(round(x, 3))

def count(x):
    if type(x) is not int or x < 0:
        raise ValueError("invalid share count")
    return x

def pci(x):
    m = re.fullmatch(r"(?:(?:[0-9a-fA-F]{4}|[0-9a-fA-F]{8}):)?([0-9a-fA-F]{2}:[0-9a-fA-F]{2}\.[0-7])", x)
    if not m:
        raise ValueError("invalid PCI address")
    return m[1].lower()

try:
    d = json.loads(sys.argv[1])
    if d.get("active") is False or str(d.get("algo", "trai")).lower() not in ("trai", "tenrai", "tenq"):
        raise ValueError("not active TRAI stats")
    gpus = d["gpus"]
    if not isinstance(gpus, list) or not gpus:
        raise ValueError("GPU stats unavailable")
    rows = [(g, rate(g["display_work_rate"])) for g in gpus]
    shares = d["shares"]
    result = {"hash": rate(d["display_work_rate"]), "acc": str(count(shares.get("accepted", 0))),
              "rej": str(count(shares.get("rejected", 0)) + count(shares.get("stale", 0))), "gpuHash": {}}
    try:
        with open("/var/tmp/stats_gpu_pcibus_jq") as f:
            addresses = json.load(f)
        lookup = {}
        for idx, address in addresses.items():
            lookup.setdefault(pci(address), []).append(idx)
        mapped = {}
        for g, r in rows:
            matches = lookup.get(pci(g["pci_bus_id"]), [])
            if len(matches) != 1 or matches[0] in mapped:
                raise ValueError("ambiguous PCI mapping")
            mapped[matches[0]] = r
        result["gpuHash"] = mapped
    except Exception:
        pass
    print(json.dumps(result, separators=(",", ":")))
except Exception:
    print("{}")
INV_PY
    exit ;;
  *hooxpu*)
    # HooXpu 2.2.2: native TCP text API, GPU rates in kH/s.
    # TRAI GPU-only; excludes CPU/secondary hashrates from SMOS reporting.
    python3 - <<'HOO_PY'
import json, math, re, socket, time
def query(command):
    deadline = time.monotonic() + 2
    chunks = bytearray()
    with socket.create_connection(("127.0.0.1", 4068), timeout=1) as sock:
        sock.sendall((command + "\n").encode("ascii"))
        while time.monotonic() < deadline:
            sock.settimeout(max(0.05, deadline - time.monotonic()))
            try:
                data = sock.recv(16384)
            except socket.timeout:
                break
            if not data:
                break
            chunks.extend(data)
            if len(chunks) > 262144:
                raise ValueError("oversized API response")
            if b"\x00" in chunks or b"\n" in chunks:
                break
    return bytes(chunks).split(b"\x00",1)[0].decode("utf-8").strip()
def fields(record):
    return dict(part.split("=",1) for part in record.strip().split(";") if "=" in part)
def khs(value):
    x = float(value)
    if not math.isfinite(x) or x < 0 or not math.isfinite(x * 1000):
        raise ValueError("invalid rate")
    return x * 1000
def count(val):
    if not re.fullmatch(r"[0-9]+", val):
        raise ValueError("invalid counter")
    return str(int(val))
def fmt(rate):
    return str(round(rate,3))
try:
    s = fields(query("summary").split("|",1)[0])
    if s.get("ALGO","").lower() not in ("tenq","tenrai","trai"):
        raise ValueError("not TenQ")
    if "hoo" not in s.get("NAME","").lower():
        raise ValueError("different miner")
    result = {"hash": fmt(khs(s["GKHS"])), "acc": count(s["GACC"]),
              "rej": count(s["GREJ"]), "gpuHash": {}}
    try:
        rows = [fields(row) for row in query("gpus").split("|") if row.strip()]
        rates = [khs(r["KHS"]) for r in rows]
        if not rows or int(s["GPUS"]) != len(rows):
            raise ValueError("GPU count mismatch")
        if float(result["hash"]) == 0 and any(rates):
            result["hash"] = fmt(sum(rates))
        with open("/var/tmp/stats_gpu_pcibus_jq") as f:
            pci = json.load(f)
        lookup = {}
        for idx, address in pci.items():
            match = re.fullmatch(r"(?:(?:[0-9a-fA-F]{4}|[0-9a-fA-F]{8}):)?([0-9a-fA-F]{2}):[0-9a-fA-F]{2}\.[0-7]",address)
            if not match: raise ValueError("invalid PCI address")
            lookup.setdefault(int(match[1],16), []).append(idx)
        mapped = {}
        gpu_ids = set()
        for row, rate in zip(rows, rates):
            gid = count(row["GPU"])
            if gid in gpu_ids: raise ValueError("duplicate GPU")
            gpu_ids.add(gid)
            bus = int(count(row["BUS"]))
            if not 0 < bus <= 255: raise ValueError("unknown bus")
            keys = lookup.get(bus, [])
            if len(keys) != 1 or keys[0] in mapped:
                raise ValueError("ambiguous PCI mapping")
            mapped[keys[0]] = fmt(rate)
        result["gpuHash"] = mapped
    except Exception:
        pass
    print(json.dumps(result, separators=(",",":")))
except Exception:
    print("{}")
HOO_PY
    exit ;;
  *koboldpool*)
    # Only the verified MCA OpenCL configuration is supported.
    [[ " $MINER_OPTIONS " == *" --opencl "* && " $MINER_OPTIONS " == *" -g all "* ]] || { echo '{}'; exit; }
    python3 - <<'PYCODE' || echo '{}'
import json, os, time, subprocess, math
path='/tmp/koboldpool-stats.json'
try:
    assert 0 <= time.time()-os.stat(path).st_mtime <= 30
    with open(path) as f: d=json.load(f)
    assert d['algo']=='mercahash' and d['hs_units']=='khs'
    with open('/var/tmp/stats_gpu_pcibus_jq') as f: pci=json.load(f)
    rows=json.loads(subprocess.check_output(['python3','/opt/smos-custom-api/opencl-gpu-map.py'],timeout=8))
    def norm(x): return x.lower().removeprefix('0000:')
    lookup={norm(v):k for k,v in pci.items()}
    assert len(rows)==len(d['hs'])==len(pci)==len(lookup)
    gpu={}
    for row in rows:
        h=float(d['hs'][row['opencl_index']])*1000
        assert math.isfinite(h) and h>=0
        gpu[lookup[norm(row['pci_bus'])]]=str(round(h,3))
    assert len(gpu)==len(pci)
    total=float(d['khs'])*1000
    assert math.isfinite(total) and total>=0
    print(json.dumps(dict(hash=str(round(total,3)),acc=str(int(d['ar'][0])),rej=str(int(d['ar'][1])),gpuHash=gpu)))
except Exception:
    print('{}')
PYCODE
    exit ;;
  *suprminer*)
    # Suprminer Tenrai / TenQ: Hive-style summary, bus_numbers in decimal.
    DATA=$(curl -fsS --max-time 5 'http://127.0.0.1:4068/summary') || { echo '{}'; exit; }
    if ! printf '%s\n' "$DATA" | jq -e '(.algo | ascii_downcase) as $a | $a == "tenrai" or $a == "tenq" or $a == "trai"' >/dev/null 2>&1; then
      printf '%s\n' "$INPUT" | bash /root/utils/miner_api.sh
      exit
    fi
    python3 - "$DATA" <<'SUPR_PY'
import json, math, re, sys
def number(x):
    if isinstance(x, bool) or not isinstance(x, (int, float)):
        raise ValueError("invalid number")
    if not math.isfinite(x) or x < 0:
        raise ValueError("invalid number")
    return x

def count(x):
    if type(x) is not int or x < 0:
        raise ValueError("invalid count")
    return x

def hs_text(x):
    return str(round(x, 3))

try:
    d = json.loads(sys.argv[1])
    if d.get("active") is False:
        raise ValueError("miner inactive")
    scale = {"hs": 1, "khs": 1000, "mhs": 1000000, "ghs": 1000000000,
             "ths": 1000000000000}[d["hs_units"].lower()]
    if not isinstance(d["hs"], list):
        raise ValueError("invalid GPU rates")
    rates = [number(number(v) * scale) for v in d["hs"]]
    total = number(sum(rates))
    result = {"hash": hs_text(total), "acc": str(count(d["ar"][0])),
              "rej": str(count(d["ar"][1])), "gpuHash": {}}
    # Never assume API GPU order equals SMOS GPU order.
    # Preserve total and shares even if the PCI mapping is unavailable/ambiguous.
    try:
        with open("/var/tmp/stats_gpu_pcibus_jq") as f:
            pci = json.load(f)
        lookup = {}
        for idx, address in pci.items():
            match = re.fullmatch(r"(?:(?:[0-9a-fA-F]{4}|[0-9a-fA-F]{8}):)?([0-9a-fA-F]{2}):[0-9a-fA-F]{2}\.[0-7]", address)
            if not match:
                raise ValueError("invalid PCI address")
            lookup.setdefault(int(match[1], 16), []).append(idx)
        buses = d["bus_numbers"]
        if not isinstance(buses, list) or len(buses) != len(rates):
            raise ValueError("bus count mismatch")
        mapped = {}
        for bus, rate in zip(buses, rates):
            if type(bus) is not int or not 0 <= bus <= 255:
                raise ValueError("invalid bus")
            keys = lookup.get(bus, [])
            if len(keys) != 1 or keys[0] in mapped:
                raise ValueError("ambiguous bus")
            mapped[keys[0]] = hs_text(rate)
        result["gpuHash"] = mapped
    except Exception:
        pass
    print(json.dumps(result, separators=(",", ":")))
except Exception:
    print("{}")
SUPR_PY
    exit ;;
  *fl4shminer*)
    # Fl4shMiner 1.6.7 reports hashrate_hs in H/s, not kH/s.
    DATA=$(curl -fsS --max-time 5 'http://127.0.0.1:4068/summary') || { echo '{}'; exit; }
    # Drop logs before passing JSON to Python (large summaries are possible).
    DATA=$(printf '%s\n' "$DATA" | jq -ce '
      select((.miner | ascii_downcase) == "fl4shminer") |
      {status,hashrate_hs,accepted,rejected,gpus: [.gpus[] |
        {id,backend,hashrate_hs,bus_id,pci_bus_id,pci_bus}]}
    ' 2>/dev/null) || { echo '{}'; exit; }
    python3 - "$DATA" <<'FL4SH_PY'
import json, math, re, subprocess, sys

def rate(x):
    if type(x) not in (int, float) or not math.isfinite(x) or x < 0:
        raise ValueError("invalid hashrate")
    return str(round(x, 3))

def count(x):
    if type(x) is not int or x < 0:
        raise ValueError("invalid count")
    return str(x)

def norm(address):
    # Accept SMOS short PCI addresses and NVML 4/8-digit PCI domains.
    m = re.fullmatch(r"(?:(?:([0-9a-f]{4}|[0-9a-f]{8})):)?([0-9a-f]{2}:[0-9a-f]{2}\.[0-7])", address.strip().lower())
    if not m:
        raise ValueError("invalid PCI address")
    return (int(m[1] or "0", 16), m[2])

try:
    d = json.loads(sys.argv[1])
    if d["status"].upper() != "MINING":
        raise ValueError("not mining")
    result = {"hash": rate(d["hashrate_hs"]), "acc": count(d["accepted"]),
              "rej": count(d["rejected"]), "gpuHash": {}}
    try:
        with open("/var/tmp/stats_gpu_pcibus_jq") as f:
            pci = json.load(f)
        lookup = {norm(v): k for k, v in pci.items()}
        if not lookup or len(lookup) != len(pci):
            raise ValueError("ambiguous SMOS PCI mapping")
        rows = d["gpus"]
        if not rows:
            raise ValueError("no GPUs")
        # Prefer explicit PCI addresses when a miner release supplies them.
        addresses = [r.get("bus_id") or r.get("pci_bus_id") or r.get("pci_bus") for r in rows]
        if all(addresses):
            keys = [lookup[norm(a)] for a in addresses]
        elif not any(addresses):
            # v1.6.7 summary has only IDs. T21's ID/power readings match
            # NVML indices. Use that convention only for a full NVIDIA rig,
            # resolving each NVML index back to SMOS PCI order.
            if not all(r.get("backend", "").upper() == "CUDA" for r in rows):
                raise ValueError("non-CUDA or mixed rig")
            ids = [r["id"] for r in rows]
            if not all(type(i) is int for i in ids) or set(ids) != set(range(len(pci))) or len(ids) != len(pci):
                raise ValueError("partial or ambiguous GPU IDs")
            raw = subprocess.check_output(
                ["nvidia-smi", "--query-gpu=index,pci.bus_id", "--format=csv,noheader,nounits"],
                text=True, timeout=4)
            nvml = {}
            for line in raw.splitlines():
                i, address = line.split(",", 1)
                i = int(i.strip())
                if i in nvml:
                    raise ValueError("duplicate NVML index")
                nvml[i] = norm(address)
            if set(nvml) != set(ids) or set(nvml.values()) != set(lookup) or len(nvml) != len(lookup):
                raise ValueError("NVML mapping does not cover SMOS")
            keys = [lookup[nvml[i]] for i in ids]
        else:
            raise ValueError("incomplete PCI addresses")
        if len(keys) != len(set(keys)):
            raise ValueError("duplicate GPU mapping")
        result["gpuHash"] = {k: rate(r["hashrate_hs"]) for k, r in zip(keys, rows)}
    except Exception:
        # Do not fabricate a per-GPU mapping. Keep total and shares.
        pass
    print(json.dumps(result, separators=(",", ":")))
except Exception:
    print("{}")
FL4SH_PY
    exit ;;
  *proxichorizo*) URL='http://127.0.0.1:4068/'; TYPE=prox ;;
  *peakminer*) URL='http://127.0.0.1:4068/summary'; TYPE=peak ;;
  *) printf '%s\n' "$INPUT" | bash /root/utils/miner_api.sh; exit ;;
esac
DATA=$(curl -fsS --max-time 5 "$URL") || { echo '{}'; exit; }
RESULT=$(printf '%s\n' "$DATA" | jq -ce --arg type "$TYPE" --slurpfile pci /var/tmp/stats_gpu_pcibus_jq '
  . as $m |
  select(($m.hashrate | type) == "number" and ($m.gpus | type) == "array") |
  {hash: ($m.hashrate | tostring),
   acc: ((if $type == "prox" then $m.shares.accepted else $m.accepted_shares end) | tostring),
   rej: ((if $type == "prox" then $m.shares.rejected else $m.invalid_shares end) | tostring),
   gpuHash: (reduce $m.gpus[] as $g ({};
     reduce ($pci[0] | to_entries[]) as $p (.;
       if ($p.value | ascii_downcase | sub("^0000:";"")) == (($g.bus_id // $g.pci_bus_id // "") | ascii_downcase | sub("^0000:";""))
       then .[$p.key] = ($g.hashrate | tostring) else . end)))
  }') || { echo '{}'; exit; }
printf '%s\n' "$RESULT"
ROUTER_V6_EOF
cat > "$WORK/opencl-gpu-map.py" <<'OPENCL_MAP_EOF'
#!/usr/bin/env python3
import ctypes as C
import json
cl=C.CDLL('/lib/x86_64-linux-gnu/libOpenCL.so.1')
P=C.c_void_p; U=C.c_uint; S=C.c_size_t
cl.clGetPlatformIDs.argtypes=[U,C.POINTER(P),C.POINTER(U)]
cl.clGetDeviceIDs.argtypes=[P,C.c_uint64,U,C.POINTER(P),C.POINTER(U)]
cl.clGetDeviceInfo.argtypes=[P,U,S,P,C.POINTER(S)]
def check(r):
    if r: raise RuntimeError('OpenCL error %d'%r)
def info(d,k):
    n=S(); check(cl.clGetDeviceInfo(d,k,0,None,C.byref(n)))
    b=C.create_string_buffer(n.value); check(cl.clGetDeviceInfo(d,k,n.value,b,None)); return b.raw
def number(d,k): return int.from_bytes(info(d,k),'little')
n=U(); check(cl.clGetPlatformIDs(0,None,C.byref(n)))
ps=(P*n.value)(); check(cl.clGetPlatformIDs(n,ps,None))
rows=[]
for p in ps:
    n=U(); r=cl.clGetDeviceIDs(p,4,0,None,C.byref(n))
    if r==-1: continue
    check(r); ds=(P*n.value)(); check(cl.clGetDeviceIDs(p,4,n,ds,None))
    for d in ds:
        name=info(d,0x102B).rstrip(b'\0').decode(errors='replace')
        row={'opencl_index':len(rows),'name':name}
        try:
            raw=info(d,0x410F)
            if len(raw)!=16: raise ValueError('unexpected PCI info size')
            domain,bus,dev,fn=(int.from_bytes(raw[i:i+4],'little') for i in range(0,16,4))
            row['pci_bus']=f'{domain:04x}:{bus:02x}:{dev:02x}.{fn}'
        except (RuntimeError,ValueError):
            try:
                bus=number(d,0x4008); slot=number(d,0x4009)
                row['pci_bus']=f'{bus:02x}:{slot>>3:02x}.{slot&7}'
            except RuntimeError as e: row['error']=str(e)
        rows.append(row)
print(json.dumps(rows,indent=2))
OPENCL_MAP_EOF
bash -n "$WORK/router.sh"
python3 - "$WORK/opencl-gpu-map.py" <<'CHECK_PY'
import sys
from pathlib import Path
p=Path(sys.argv[1])
compile(p.read_bytes(), str(p), "exec")
CHECK_PY
# Prepare the new hook without changing the official miner_api.sh.
cp -a "$STATS" "$STAGE"
python3 - "$STAGE" <<'PATCH_PY'
from pathlib import Path
import sys
p=Path(sys.argv[1])
s=p.read_bytes()
old=b"cat /root/utils/miner_api.sh"
new=b"cat /opt/smos-custom-api/router.sh"
if s.count(old)==1 and s.count(new)==0:
    p.write_bytes(s.replace(old,new,1))
elif s.count(old)==0 and s.count(new)==1:
    pass
else:
    raise SystemExit("Unexpected stats_rig.sh layout; no hook changed.")
PATCH_PY
bash -n "$STAGE"
# The files are already up to date: no unnecessary backups or rewrites.
if cmp -s "$WORK/router.sh" "$DIR/router.sh" && cmp -s "$WORK/opencl-gpu-map.py" "$DIR/opencl-gpu-map.py" && cmp -s "$STAGE" "$STATS"; then
  echo "API V6.1 already installed."
else
  BACKUP=$(mktemp -d "$DIR/backup-$(date +%Y%m%d-%H%M%S)-XXXXXXXX")
  cp -a "$STATS" "$BACKUP/stats_rig.sh"
  for name in router.sh opencl-gpu-map.py; do
    if [[ -f "$DIR/$name" ]]; then
      cp -a "$DIR/$name" "$BACKUP/$name"
    fi
  done
  chmod 755 "$WORK/router.sh" "$WORK/opencl-gpu-map.py"
  CHANGED=1
  mv -f "$WORK/opencl-gpu-map.py" "$DIR/opencl-gpu-map.py"
  mv -f "$WORK/router.sh" "$DIR/router.sh"
  if ! cmp -s "$STAGE" "$STATS"; then
    mv -f "$STAGE" "$STATS"
  fi
  COMMITTED=1
  echo "API V6.1 INSTALL OK"
  echo "Backup: $BACKUP"
fi

# Install the self-repair helper and units after committing the API.
# Existing compatible units are reused, without creating a second timer.
cat > "$WORK/smos-api-autofix.py" <<'AUTOFIX_PY'
import os, shutil, tempfile, subprocess
from pathlib import Path

p = Path("/root/utils/stats_rig.sh")
router = Path("/opt/smos-custom-api/router.sh")
old = b"cat /root/utils/miner_api.sh"
new = b"cat /opt/smos-custom-api/router.sh"

if not p.is_file() or p.is_symlink() or not router.is_file():
    raise SystemExit("Missing API files")

data = p.read_bytes()

if data.count(new) == 1 and data.count(old) == 0:
    raise SystemExit(0)

if data.count(old) != 1 or data.count(new) != 0:
    raise SystemExit("Unsupported SMOS hook layout")

fd, tmp = tempfile.mkstemp(dir=p.parent)
os.close(fd)

try:
    shutil.copy2(p, tmp)
    s = p.stat()
    os.chown(tmp, s.st_uid, s.st_gid)
    Path(tmp).write_bytes(data.replace(old, new, 1))
    subprocess.run(["bash", "-n", tmp], check=True)
    if p.read_bytes() != data:
        raise SystemExit("SMOS update in progress")
    shutil.copy2(p, "/opt/smos-custom-api/stats_rig.sh.pre-autofix")
    os.replace(tmp, p)
    print("SMOS API HOOK REPAIRED")
finally:
    if os.path.exists(tmp):
        os.unlink(tmp)
AUTOFIX_PY
cat > "$WORK/smos-api-autofix.service" <<'AUTOFIX_SERVICE'
[Unit]
Description=SMOS Custom API Auto Repair

[Service]
Type=oneshot
ExecStart=/usr/bin/python3 /usr/local/sbin/smos-api-autofix.py
AUTOFIX_SERVICE
cat > "$WORK/smos-api-autofix.timer" <<'AUTOFIX_TIMER'
[Unit]
Description=Check SMOS API every 60 seconds

[Timer]
OnBootSec=20s
OnUnitActiveSec=60s
AccuracySec=5s

[Install]
WantedBy=timers.target
AUTOFIX_TIMER
python3 - "$WORK/smos-api-autofix.py" <<'CHECK_AUTOFIX'
import sys
from pathlib import Path
p = Path(sys.argv[1])
compile(p.read_bytes(), str(p), "exec")
CHECK_AUTOFIX

# Use atomic replacements so a running timer never reads a partially written helper.
publish_file() {
  local file="$1" dest="$2" mode="$3" tmp
  if [[ -f "$dest" && ! -L "$dest" ]] && cmp -s "$file" "$dest"; then
    chmod "$mode" "$dest"
    return
  fi
  tmp=$(mktemp -p "$(dirname "$dest")" .smos-autofix.XXXXXXXX)
  if ! install -m "$mode" "$file" "$tmp" || ! mv -fT "$tmp" "$dest"; then
    rm -f "$tmp"
    return 1
  fi
}
install -d -m 755 /usr/local/sbin /etc/systemd/system
publish_file "$WORK/smos-api-autofix.py" /usr/local/sbin/smos-api-autofix.py 755
publish_file "$WORK/smos-api-autofix.service" /etc/systemd/system/smos-api-autofix.service 644
publish_file "$WORK/smos-api-autofix.timer" /etc/systemd/system/smos-api-autofix.timer 644
systemctl daemon-reload
systemctl start smos-api-autofix.service
systemctl enable --now smos-api-autofix.timer
systemctl is-enabled --quiet smos-api-autofix.timer
systemctl is-active --quiet smos-api-autofix.timer
echo "API AUTO FIX OK (enabled and active)"
echo "API V6.1 ALL-IN-ONE OK"
echo "No miner restart required."
echo "Current API output ({} may mean miner is starting):"
printf '{}\n' | bash "$DIR/router.sh" || echo '{}'

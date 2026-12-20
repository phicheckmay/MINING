#!/bin/bash
# SMOS custom API router v6 (2026-12-21)
source /root/config.txt
INPUT=$(cat)
case "${MINER_OPTIONS,,}" in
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

#!/bin/bash
source /root/config.txt
INPUT=$(cat)
case "${MINER_OPTIONS,,}" in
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

#!/bin/bash
source /root/config.txt
INPUT=$(cat)
case "${MINER_OPTIONS,,}" in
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

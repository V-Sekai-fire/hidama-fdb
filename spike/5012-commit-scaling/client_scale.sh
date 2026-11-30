#!/usr/bin/env bash
# Hold the cluster fixed, scale CLIENTS: run K generator containers at once and sum commits/s, to
# find the offered load at which the cluster (not the single client) becomes the bottleneck.
# Usage: client_scale.sh <K-clients> <P-per-client>. Assumes run.sh already stood up node1..nodeN.
set -u
K="${1:-4}"; P="${2:-96}"
IMG=localhost/hidama-fdb-spike:test
TLSDIR=/home/fire/hidama-fdb-fly-spike/tls
PODMAN=$(which podman)
HERE="$(cd "$(dirname "$0")" && pwd)"
OUT="$HERE/evidence/clients_K${K}.txt"; : > "$OUT"
CA=$(base64 -w0 "$TLSDIR/rootCA.crt"); TCERT=$(base64 -w0 "$TLSDIR/tester.crt"); TKEY=$(base64 -w0 "$TLSDIR/tester.key")
CF=$(sudo -n "$PODMAN" exec node1 sh -c 'cat /etc/foundationdb/fdb.cluster' 2>/dev/null)
GEN=$(base64 -w0 "$HERE/commit_gen.py")
NODES=$(sudo -n "$PODMAN" ps --format '{{.Names}}' | grep -E '^node[0-9]+$' | sort | tr '\n' ' ')
for k in $(seq 1 "$K"); do
  sudo -n "$PODMAN" rm -f "cg$k" >/dev/null 2>&1
  sudo -n "$PODMAN" run -d --name "cg$k" --network spikenet --ip6 "fd00:dead:beef::$((100+k))" \
    -e ROLE=tester -e FLY_PRIVATE_IP="fd00:dead:beef::$((100+k))" -e FDB_CLUSTER="$CF" \
    -e TLS_CA="$CA" -e TLS_CERT="$TCERT" -e TLS_KEY="$TKEY" "$IMG" >/dev/null 2>&1
done
sleep 6
for k in $(seq 1 "$K"); do
  sudo -n "$PODMAN" exec "cg$k" sh -c "echo $GEN | base64 -d > /tmp/cg.py; apt-get update -qq >/dev/null 2>&1; apt-get install -y -qq python3-pip >/dev/null 2>&1; pip install -q --break-system-packages foundationdb==7.4.10 >/dev/null 2>&1" >/dev/null 2>&1 &
done
wait
echo "K=$K P=$P nodes=[$NODES] cluster=$CF" >> "$OUT"
# fire all K clients at once, each writes its line to a file, then sum
for k in $(seq 1 "$K"); do
  ( sudo -n "$PODMAN" exec "cg$k" sh -c ". /etc/fdbtls/env; python3 /tmp/cg.py $P 8 $k" 2>&1 | grep '^P=' > /tmp/cg_$k.out ) &
done
sleep 4
FC='. /etc/fdbtls/env; fdbcli -C /etc/foundationdb/fdb.cluster'
LIM=$(timeout 15 sudo -n "$PODMAN" exec node1 sh -c "$FC --exec 'status json'" 2>/dev/null | python3 -c "import json,sys
try: print(json.load(sys.stdin)['cluster']['qos'].get('performance_limited_by',{}).get('name'))
except: print('?')" 2>/dev/null)
CPU=$(sudo -n "$PODMAN" stats --no-stream --format '{{.Name}}={{.CPU}}' $NODES 2>/dev/null | sed 's/=\([0-9]*\.[0-9]\).*/=\1/' | tr '\n' ' ')
wait
TOT=$(cat /tmp/cg_*.out | grep -oE 'commits/s=[0-9]+' | cut -d= -f2 | paste -sd+ | bc)
echo "mid-run limited_by=$LIM | node cpu: $CPU" >> "$OUT"
echo "per-client: $(cat /tmp/cg_*.out | tr '\n' ' ')" >> "$OUT"
echo "AGGREGATE commits/s = $TOT" >> "$OUT"
rm -f /tmp/cg_*.out
cat "$OUT"

#!/usr/bin/env bash
# Commit-scaling apparatus (local, rootful podman). Recreate a clean N-node memory-engine FDB
# cluster over TLS, then ramp a pure single-row-commit load and record commits/s + the limiting
# role at each step. Usage: run.sh <N-nodes>   (N>=3 for triple). Re-runnable.
set -u
N="${1:-3}"
IMG=localhost/hidama-fdb-spike:test
TLSDIR=/home/fire/hidama-fdb-fly-spike/tls          # OU-only verify, so one leaf cert serves every node
PODMAN=$(which podman)
HERE="$(cd "$(dirname "$0")" && pwd)"
OUT="$HERE/evidence/N${N}.txt"; : > "$OUT"
sudo -n "$PODMAN" network inspect spikenet >/dev/null 2>&1 || sudo -n "$PODMAN" network create --ipv6 --subnet fd00:dead:beef::/64 spikenet >/dev/null
CA=$(base64 -w0 "$TLSDIR/rootCA.crt"); CERT=$(base64 -w0 "$TLSDIR/node1.crt"); KEY=$(base64 -w0 "$TLSDIR/node1.key")
TCERT=$(base64 -w0 "$TLSDIR/tester.crt"); TKEY=$(base64 -w0 "$TLSDIR/tester.key")

for n in $(seq 1 "$N"); do sudo -n "$PODMAN" rm -f "node$n" >/dev/null 2>&1; done
sudo -n "$PODMAN" rm -f cgtester >/dev/null 2>&1
# Coordinators must be a small fixed quorum (3), not every process — all nodes point at the same 3.
NC=$(( N < 3 ? N : 3 ))
ips=""
for n in $(seq 1 "$NC"); do ips="$ips [fd00:dead:beef::$((16+n))]:4500:tls"; done
CF="hidama:spike@$(echo $ips | tr ' ' ',')"
echo "N=$N coordinators=$NC  FDB_CLUSTER=$CF" >> "$OUT"
for n in $(seq 1 "$N"); do
  ip="fd00:dead:beef::$((16+n))"
  sudo -n "$PODMAN" run -d --name "node$n" --network spikenet --ip6 "$ip" \
    -e ROLE=node -e FLY_PRIVATE_IP="$ip" -e FDB_CLUSTER="$CF" \
    -e TLS_CA="$CA" -e TLS_CERT="$CERT" -e TLS_KEY="$KEY" "$IMG" >/dev/null 2>&1
done
sudo -n "$PODMAN" run -d --name cgtester --network spikenet --ip6 fd00:dead:beef::90 \
  -e ROLE=tester -e FLY_PRIVATE_IP=fd00:dead:beef::90 -e FDB_CLUSTER="$CF" \
  -e TLS_CA="$CA" -e TLS_CERT="$TCERT" -e TLS_KEY="$TKEY" "$IMG" >/dev/null 2>&1
sleep 14
FC='. /etc/fdbtls/env; fdbcli -C /etc/foundationdb/fdb.cluster'
echo "configure: $(timeout 50 sudo -n "$PODMAN" exec node1 sh -c "$FC --exec 'configure new triple memory'" 2>&1 | grep -v 'Long delay' | tail -1)" >> "$OUT"
PX="${2:-0}"   # optional: parallelize the commit path across the extra processes
if [ "$PX" -gt 0 ]; then
  echo "configure roles: $(timeout 40 sudo -n "$PODMAN" exec node1 sh -c "$FC --exec 'configure commit_proxies=$PX grv_proxies=1 resolvers=$PX logs=$PX'" 2>&1 | grep -v 'Long delay' | tail -1)" >> "$OUT"
fi
sleep 14
echo "status: $(timeout 20 sudo -n "$PODMAN" exec node1 sh -c "$FC --exec 'status minimal'" 2>&1 | grep -v 'Long delay' | tail -1)" >> "$OUT"
GEN=$(base64 -w0 "$HERE/commit_gen.py")
sudo -n "$PODMAN" exec cgtester sh -c "echo $GEN | base64 -d > /tmp/cg.py; apt-get update -qq >/dev/null 2>&1; apt-get install -y -qq python3-pip >/dev/null 2>&1; pip install -q --break-system-packages foundationdb==7.4.10 >/dev/null 2>&1" >/dev/null 2>&1
echo "=== LADDER (write-only single-row commits, 6s) ===" >> "$OUT"
for P in 32 64 128 256; do
  line=$(timeout 60 sudo -n "$PODMAN" exec cgtester sh -c ". /etc/fdbtls/env; python3 /tmp/cg.py $P 6 1" 2>&1 | grep '^P=')
  cpu=$(sudo -n "$PODMAN" stats --no-stream --format '{{.Name}}={{.CPU}}' $(for n in $(seq 1 $N); do echo -n "node$n "; done) cgtester 2>/dev/null | sed 's/=\([0-9]*\.[0-9]\).*/=\1/' | tr '\n' ' ')
  lim=$(timeout 15 sudo -n "$PODMAN" exec node1 sh -c "$FC --exec 'status json'" 2>/dev/null | python3 -c "import json,sys
try: print(json.load(sys.stdin)['cluster']['qos'].get('performance_limited_by',{}).get('name'))
except: print('?')" 2>/dev/null)
  echo "$line | limited_by=$lim | cpu: $cpu" >> "$OUT"
done
cat "$OUT"

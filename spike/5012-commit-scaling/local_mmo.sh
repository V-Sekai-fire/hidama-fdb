#!/usr/bin/env bash
# Local debug mirror of the Fly prototype: N multi-process nodes + 1 async MMO client, so the
# VR-player generator and the commit-proxy config are shaken out for free before paying for Fly.
# Usage: local_mmo.sh <N-nodes> <PROCS-per-node> <commit_proxies> <client-procs> <threads>
set -u
N="${1:-3}"; PROCS="${2:-4}"; PX="${3:-3}"; CPROC="${4:-2}"; THR="${5:-50}"
IMG=localhost/hidama-fdb-spike:test; TLSDIR=/home/fire/hidama-fdb-fly-spike/tls
PODMAN=$(which podman); HERE="$(cd "$(dirname "$0")" && pwd)"
OUT="$HERE/evidence/local_mmo.txt"; : > "$OUT"
sudo -n "$PODMAN" network inspect spikenet >/dev/null 2>&1 || sudo -n "$PODMAN" network create --ipv6 --subnet fd00:dead:beef::/64 spikenet >/dev/null
CA=$(base64 -w0 "$TLSDIR/rootCA.crt"); CERT=$(base64 -w0 "$TLSDIR/node1.crt"); KEY=$(base64 -w0 "$TLSDIR/node1.key")
TCERT=$(base64 -w0 "$TLSDIR/tester.crt"); TKEY=$(base64 -w0 "$TLSDIR/tester.key")
for n in $(seq 1 "$N"); do sudo -n "$PODMAN" rm -f "node$n" >/dev/null 2>&1; done
sudo -n "$PODMAN" rm -f mmoclient >/dev/null 2>&1
NC=$(( N<3 ? N : 3 )); ips=""
for n in $(seq 1 "$NC"); do ips="$ips [fd00:dead:beef::$((16+n))]:4500:tls"; done
CF="hidama:spike@$(echo $ips | tr ' ' ',')"
echo "N=$N PROCS=$PROCS proxies=$PX coord=$NC CF=$CF" >> "$OUT"
for n in $(seq 1 "$N"); do
  ip="fd00:dead:beef::$((16+n))"
  sudo -n "$PODMAN" run -d --name "node$n" --network spikenet --ip6 "$ip" \
    -e ROLE=node -e FLY_PRIVATE_IP="$ip" -e FDB_CLUSTER="$CF" -e WEFT_FDB_PROCS="$PROCS" \
    -e FDB_MEMORY=1200MiB -e FDB_STORAGE_MEMORY=400MiB -e FDB_CACHE_MEMORY=200MiB \
    -e TLS_CA="$CA" -e TLS_CERT="$CERT" -e TLS_KEY="$KEY" "$IMG" >/dev/null 2>&1
done
sudo -n "$PODMAN" run -d --name mmoclient --network spikenet --ip6 fd00:dead:beef::90 \
  -e ROLE=tester -e FLY_PRIVATE_IP=fd00:dead:beef::90 -e FDB_CLUSTER="$CF" \
  -e TLS_CA="$CA" -e TLS_CERT="$TCERT" -e TLS_KEY="$TKEY" "$IMG" >/dev/null 2>&1
sleep 14
FC='. /etc/fdbtls/env; fdbcli -C /etc/foundationdb/fdb.cluster'
echo "configure: $(timeout 50 sudo -n "$PODMAN" exec node1 sh -c "$FC --exec 'configure new triple memory'" 2>&1 | grep -v 'Long delay' | tail -1)" >> "$OUT"
echo "roles: $(timeout 40 sudo -n "$PODMAN" exec node1 sh -c "$FC --exec 'configure commit_proxies=$PX grv_proxies=1 resolvers=$PX logs=$PX'" 2>&1 | grep -v 'Long delay' | tail -1)" >> "$OUT"
sleep 14
echo "recruited: $(sudo -n "$PODMAN" exec node1 sh -c "$FC --exec 'status json'" 2>/dev/null | python3 -c "import json,sys
c=json.load(sys.stdin)['cluster']; r={}
for p in c['processes'].values():
 for ro in p.get('roles',[]): r[ro['role']]=r.get(ro['role'],0)+1
print({k:r[k] for k in ('commit_proxy','grv_proxy','resolver','log','storage') if k in r})")" >> "$OUT"
GEN=$(base64 -w0 "$HERE/mmo_gen.py")
sudo -n "$PODMAN" exec mmoclient sh -c "echo $GEN | base64 -d > /tmp/mmo.py; apt-get update -qq >/dev/null 2>&1; apt-get install -y -qq python3-pip >/dev/null 2>&1; pip install -q --break-system-packages foundationdb==7.4.10 >/dev/null 2>&1" >/dev/null 2>&1
echo "=== MMO run (procs=$CPROC threads=$THR, flat-out, 8s) ===" >> "$OUT"
LINE=$(timeout 60 sudo -n "$PODMAN" exec mmoclient sh -c ". /etc/fdbtls/env; python3 /tmp/mmo.py $CPROC $THR 8 1" 2>&1 | grep '^players=')
CPU=$(sudo -n "$PODMAN" stats --no-stream --format '{{.Name}}={{.CPU}}' $(for n in $(seq 1 $N); do echo -n "node$n "; done) mmoclient 2>/dev/null | sed 's/=\([0-9]*\.[0-9]\).*/=\1/' | tr '\n' ' ')
LIM=$(timeout 15 sudo -n "$PODMAN" exec node1 sh -c "$FC --exec 'status json'" 2>/dev/null | python3 -c "import json,sys
try: print(json.load(sys.stdin)['cluster']['qos'].get('performance_limited_by',{}).get('name'))
except: print('?')")
echo "$LINE | limited_by=$LIM | cpu: $CPU" >> "$OUT"
cat "$OUT"

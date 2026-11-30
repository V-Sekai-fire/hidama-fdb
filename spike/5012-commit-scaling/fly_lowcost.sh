#!/usr/bin/env bash
# Machine-count bottleneck on the LOWEST-COST preset. Everything on shared-cpu-1x (burstable, cheapest).
# Cluster = 6 tiny nodes (WEFT_FDB_PROCS=1 → 6 procs); ramp client machines 6->12->18. Watch whether
# commits/s caps on the cheap cluster's burstable cores (max proc CPU climbs) or on client count
# (CPU stays low, throughput flattens). Memory engine. Auto-destroys. evidence/fly_lowcost.txt.
set -u
export PATH="$HOME/.nix-profile/bin:$PATH"
SP=/tmp/claude-1000/-home-fire/916ee5f5-ea6c-4805-be2d-796669804508/scratchpad
HERE="$(cd "$(dirname "$0")" && pwd)"; OUT="$HERE/evidence/fly_lowcost.txt"; : > "$OUT"
TLSDIR=/home/fire/hidama-fdb-fly-spike/tls; APP=hidama-fdb-spike; REGION=iad
fly.exe auth token 2>/dev/null | tr -d '\r\n' > "$SP/flytok"; export FLY_ACCESS_TOKEN=$(cat "$SP/flytok")
# Guaranteed GC: destroy the app on ANY exit (normal, error, Ctrl-C, TERM) so an interrupted run
# never leaks machines/volumes. SIGKILL is the only case this can't catch (then clean up by hand).
trap 'flyctl apps destroy "$APP" --yes >/dev/null 2>&1 || true' EXIT INT TERM
cd /home/fire/hidama-fdb-fly-spike
flyctl apps create "$APP" --org personal >>"$OUT" 2>&1
IMG=$(flyctl deploy --build-only --push -a "$APP" 2>&1 | grep -oE 'registry\.fly\.io/[^ ]+' | tail -1)
echo "image=$IMG  (all shared-cpu-1x)" >>"$OUT"
run_m(){ for t in 1 2 3 4 5; do o=$(flyctl machine run "$IMG" -a "$APP" -r "$REGION" "$@" 2>&1); id=$(echo "$o"|grep -oiE 'Machine ID: [0-9a-f]+'|awk '{print $3}'); [ -n "$id" ] && { echo "$id"; return; }; sleep 5; done; echo FAIL; }
declare -A MID
for n in $(seq 1 6); do MID[node$n]=$(run_m --vm-size shared-cpu-1x --vm-memory 2048 --env ROLE=node --env WEFT_FDB_PROCS=1 --env FDB_MEMORY=1200MiB --env FDB_STORAGE_MEMORY=400MiB --env FDB_CACHE_MEMORY=200MiB --name node$n); done
for c in $(seq 1 18); do MID[cg$c]=$(run_m --vm-size shared-cpu-1x --vm-memory 1024 --env ROLE=tester --name cg$c); done
echo "machines: 6 nodes + 18 clients (all shared-cpu-1x)" >>"$OUT"
sleep 3
flyctl machines list -a "$APP" --json > "$SP/mm.json"
CF=$(python3 -c "import json;m=json.load(open('$SP/mm.json'));ip={x['name']:x['private_ip'] for x in m};print('hidama:spike@'+','.join('['+ip['node%d'%i]+']:4500:tls' for i in (1,2,3)))")
echo "CF=$CF" >>"$OUT"
CA=$(base64 -w0 "$TLSDIR/rootCA.crt"); NCERT=$(base64 -w0 "$TLSDIR/node1.crt"); NKEY=$(base64 -w0 "$TLSDIR/node1.key")
TCERT=$(base64 -w0 "$TLSDIR/tester.crt"); TKEY=$(base64 -w0 "$TLSDIR/tester.key")
for n in $(seq 1 6); do flyctl machine update "${MID[node$n]}" -a "$APP" --env ROLE=node --env WEFT_FDB_PROCS=1 --env FDB_MEMORY=1200MiB --env FDB_STORAGE_MEMORY=400MiB --env FDB_CACHE_MEMORY=200MiB --env "FDB_CLUSTER=$CF" --env "TLS_CA=$CA" --env "TLS_CERT=$NCERT" --env "TLS_KEY=$NKEY" --yes >/dev/null 2>&1; done
for c in $(seq 1 18); do flyctl machine update "${MID[cg$c]}" -a "$APP" --env ROLE=tester --env "FDB_CLUSTER=$CF" --env "TLS_CA=$CA" --env "TLS_CERT=$TCERT" --env "TLS_KEY=$TKEY" --yes >/dev/null 2>&1; done
N1=${MID[node1]}
FC="fdbcli --tls-certificate-file /etc/fdbtls/cert.pem --tls-key-file /etc/fdbtls/key.pem --tls-ca-file /etc/fdbtls/ca.pem --tls-verify-peers Check.Valid=1,Subject.OU=hidama-fdb-spike"
ssh(){ local b; b=$(printf '%s' "$2" | base64 -w0); flyctl ssh console -a "$APP" --machine "$1" -C "sh -c \"echo $b | base64 -d | sh\"" 2>&1 | grep -vE '^Connecting|WARNING|Update avail'; }
for i in $(seq 1 30); do s=$(ssh "$N1" "$FC --exec 'status minimal'" | tail -1); echo "wait $i: $s" >>"$OUT"; echo "$s"|grep -qiE 'available' && break; sleep 6; done
for i in $(seq 1 12); do r=$(ssh "$N1" "$FC --exec 'configure new triple memory'" | tail -1); echo "cfg $i: $r" >>"$OUT"; echo "$r"|grep -qiE 'Database created|already' && break; sleep 6; done
ssh "$N1" "$FC --exec 'configure commit_proxies=2 grv_proxies=2 resolvers=1 logs=1'" >/dev/null 2>&1; sleep 12
GEN=$(base64 -w0 "$HERE/mmo_gen.py")
for c in $(seq 1 18); do ssh "${MID[cg$c]}" "echo $GEN | base64 -d > /tmp/mmo.py; apt-get update -qq >/dev/null 2>&1; apt-get install -y -qq python3-pip >/dev/null 2>&1; pip install -q --break-system-packages foundationdb==7.4.10 >/dev/null 2>&1" >/dev/null 2>&1 & done
wait
echo "=== LOW-COST LADDER (6x shared-cpu-1x cluster, cp=2 grv=2; each client 1x150, 7s) ===" >>"$OUT"
ladder(){ for c in $(seq 1 "$1"); do ( ssh "${MID[cg$c]}" ". /etc/fdbtls/env; python3 /tmp/mmo.py 1 150 7 $c" 2>&1 | grep '^players=' > "$SP/w_$c.out" ) & done
  sleep 3
  LIM=$(ssh "$N1" "$FC --exec 'status json'" | python3 -c "import json,sys
try:
 c=json.load(sys.stdin)['cluster']; print(c['qos'].get('performance_limited_by',{}).get('name'),'maxproccpu=%d%%'%round(max((p.get('cpu',{}).get('usage_cores',0) for p in c['processes'].values()),default=0)*100))
except: print('?')")
  wait
  TOT=$(cat "$SP"/w_*.out | grep -oE 'commits/s=[0-9]+' | cut -d= -f2 | paste -sd+ | bc)
  P99=$(cat "$SP"/w_*.out | grep -oE 'p99=[0-9.]+' | sort -t= -k2 -n | tail -1)
  echo "clients=$1 -> commits/s=$TOT $P99(max) | $LIM" >>"$OUT"
  rm -f "$SP"/w_*.out; }
ladder 6
ladder 12
ladder 18
echo "=== TEARDOWN ===" >>"$OUT"
flyctl apps destroy "$APP" --yes >>"$OUT" 2>&1
echo "apps left: $(flyctl apps list 2>&1 | grep -c hidama)" >>"$OUT"
shred -u "$SP/flytok" 2>/dev/null || rm -f "$SP/flytok"
cat "$OUT"

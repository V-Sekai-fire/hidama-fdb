#!/usr/bin/env bash
# Whack-a-mole round 3: the committer tier. Commit path fully provisioned (cp=4 grv=4 res=4 log=4);
# ramp the number of MMO VR-player client machines (2->4->6) and see whether commits/s keeps scaling
# with committers (store not the limit -> the mole has moved up to the sim/logic tier = the M2 logic
# database milestone) or whether an FDB role finally saturates (node CPU climbs / a role-specific
# limiter). Low-latency Fly 6PN. Auto-destroys. evidence/fly_whackamole4.txt.
set -u
export PATH="$HOME/.nix-profile/bin:$PATH"
SP=/tmp/claude-1000/-home-fire/916ee5f5-ea6c-4805-be2d-796669804508/scratchpad
HERE="$(cd "$(dirname "$0")" && pwd)"; OUT="$HERE/evidence/fly_whackamole4.txt"; : > "$OUT"
TLSDIR=/home/fire/hidama-fdb-fly-spike/tls; APP=hidama-fdb-spike; REGION=iad
fly.exe auth token 2>/dev/null | tr -d '\r\n' > "$SP/flytok"; export FLY_ACCESS_TOKEN=$(cat "$SP/flytok")
trap 'flyctl apps destroy "$APP" --yes >/dev/null 2>&1 || true' EXIT INT TERM
cd /home/fire/hidama-fdb-fly-spike
flyctl apps create "$APP" --org personal >>"$OUT" 2>&1
IMG=$(flyctl deploy --build-only --push -a "$APP" 2>&1 | grep -oE 'registry\.fly\.io/[^ ]+' | tail -1)
echo "image=$IMG" >>"$OUT"
run_m(){ for t in 1 2 3 4 5; do o=$(flyctl machine run "$IMG" -a "$APP" -r "$REGION" "$@" 2>&1); id=$(echo "$o"|grep -oiE 'Machine ID: [0-9a-f]+'|awk '{print $3}'); [ -n "$id" ] && { echo "$id"; return; }; sleep 5; done; echo FAIL; }
declare -A MID
for n in 1 2 3 4 5 6; do MID[node$n]=$(run_m --vm-size performance-4x --vm-memory 8192 --env ROLE=node --env WEFT_FDB_PROCS=4 --env FDB_MEMORY=1600MiB --env FDB_STORAGE_MEMORY=512MiB --env FDB_CACHE_MEMORY=256MiB --name node$n); done
for c in $(seq 1 16); do MID[cg$c]=$(run_m --vm-size shared-cpu-4x --vm-memory 2048 --env ROLE=tester --name cg$c); done
echo "machines: 6 nodes + 16 clients" >>"$OUT"
sleep 3
flyctl machines list -a "$APP" --json > "$SP/mm.json"
CF=$(python3 -c "import json;m=json.load(open('$SP/mm.json'));ip={x['name']:x['private_ip'] for x in m};print('hidama:spike@'+','.join('['+ip['node%d'%i]+']:4500:tls' for i in (1,2,3)))")
echo "CF=$CF" >>"$OUT"
CA=$(base64 -w0 "$TLSDIR/rootCA.crt"); NCERT=$(base64 -w0 "$TLSDIR/node1.crt"); NKEY=$(base64 -w0 "$TLSDIR/node1.key")
TCERT=$(base64 -w0 "$TLSDIR/tester.crt"); TKEY=$(base64 -w0 "$TLSDIR/tester.key")
for n in 1 2 3 4 5 6; do flyctl machine update "${MID[node$n]}" -a "$APP" --env ROLE=node --env WEFT_FDB_PROCS=4 --env FDB_MEMORY=1600MiB --env FDB_STORAGE_MEMORY=512MiB --env FDB_CACHE_MEMORY=256MiB --env "FDB_CLUSTER=$CF" --env "TLS_CA=$CA" --env "TLS_CERT=$NCERT" --env "TLS_KEY=$NKEY" --yes >/dev/null 2>&1; done
for c in $(seq 1 16); do flyctl machine update "${MID[cg$c]}" -a "$APP" --env ROLE=tester --env "FDB_CLUSTER=$CF" --env "TLS_CA=$CA" --env "TLS_CERT=$TCERT" --env "TLS_KEY=$TKEY" --yes >/dev/null 2>&1; done
N1=${MID[node1]}
FC="fdbcli --tls-certificate-file /etc/fdbtls/cert.pem --tls-key-file /etc/fdbtls/key.pem --tls-ca-file /etc/fdbtls/ca.pem --tls-verify-peers Check.Valid=1,Subject.OU=hidama-fdb-spike"
ssh(){ local b; b=$(printf '%s' "$2" | base64 -w0); flyctl ssh console -a "$APP" --machine "$1" -C "sh -c \"echo $b | base64 -d | sh\"" 2>&1 | grep -vE '^Connecting|WARNING|Update avail'; }
for i in $(seq 1 30); do s=$(ssh "$N1" "$FC --exec 'status minimal'" | tail -1); echo "wait $i: $s" >>"$OUT"; echo "$s"|grep -qiE 'available' && break; sleep 6; done
for i in $(seq 1 12); do r=$(ssh "$N1" "$FC --exec 'configure new triple memory'" | tail -1); echo "cfg $i: $r" >>"$OUT"; echo "$r"|grep -qiE 'Database created|already' && break; sleep 6; done
ssh "$N1" "$FC --exec 'configure commit_proxies=4 grv_proxies=4 resolvers=4 logs=4'" >/dev/null 2>&1; sleep 12
GEN=$(base64 -w0 "$HERE/mmo_gen.py")
for c in $(seq 1 16); do ssh "${MID[cg$c]}" "echo $GEN | base64 -d > /tmp/mmo.py; apt-get update -qq >/dev/null 2>&1; apt-get install -y -qq python3-pip >/dev/null 2>&1; pip install -q --break-system-packages foundationdb==7.4.10 >/dev/null 2>&1" >/dev/null 2>&1 & done
wait
echo "=== COMMITTER LADDER (cp=4 grv=4 res=4 log=4; each client = 2 x 200 = 400 VR players, 7s) ===" >>"$OUT"
ladder(){ # K clients
  for c in $(seq 1 "$1"); do ( ssh "${MID[cg$c]}" ". /etc/fdbtls/env; python3 /tmp/mmo.py 2 200 7 $c" 2>&1 | grep '^players=' > "$SP/w_$c.out" ) & done
  sleep 3
  LIM=$(ssh "$N1" "$FC --exec 'status json'" | python3 -c "import json,sys
try:
 c=json.load(sys.stdin)['cluster']; q=c['qos']
 cpu=max((p.get('cpu',{}).get('usage_cores',0) for p in c['processes'].values()), default=0)
 print(q.get('performance_limited_by',{}).get('name'), 'maxcpu=%d%%'%round(cpu*100))
except: print('?')")
  wait
  TOT=$(cat "$SP"/w_*.out | grep -oE 'commits/s=[0-9]+' | cut -d= -f2 | paste -sd+ | bc)
  P99=$(cat "$SP"/w_*.out | grep -oE 'p99=[0-9.]+' | sort -t= -k2 -n | tail -1)
  echo "clients=$1 ($(($1*400)) players) -> commits/s=$TOT $P99(max) | $LIM" >>"$OUT"
  rm -f "$SP"/w_*.out
}
ladder 8
ladder 12
ladder 16
echo "=== TEARDOWN ===" >>"$OUT"
flyctl apps destroy "$APP" --yes >>"$OUT" 2>&1
echo "apps left: $(flyctl apps list 2>&1 | grep -c hidama)" >>"$OUT"
shred -u "$SP/flytok" 2>/dev/null || rm -f "$SP/flytok"
cat "$OUT"

#!/usr/bin/env bash
# Real-Fly MMO prototype: MiniZinc fleet (6x perf-4x multi-proc cluster + 2x perf-2x async MMO
# clients), memory engine, commit-proxy slope {1,2,4}, VR-player load from both clients at once.
# Low-latency 6PN is the point: it is what the local podman bridge could not provide. Auto-destroys
# the app at the end (billing safety). Writes evidence/fly_mmo.txt.
set -u
export PATH="$HOME/.nix-profile/bin:$PATH"
SP=/tmp/claude-1000/-home-fire/916ee5f5-ea6c-4805-be2d-796669804508/scratchpad
HERE="$(cd "$(dirname "$0")" && pwd)"; OUT="$HERE/evidence/fly_mmo.txt"; : > "$OUT"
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
for c in 1 2; do MID[cg$c]=$(run_m --vm-size performance-2x --vm-memory 2048 --env ROLE=tester --name cg$c); done
echo "machines: $(for k in "${!MID[@]}"; do echo -n "$k=${MID[$k]} "; done)" >>"$OUT"
sleep 3
flyctl machines list -a "$APP" --json > "$SP/mm.json"
CF=$(python3 -c "import json;m=json.load(open('$SP/mm.json'));ip={x['name']:x['private_ip'] for x in m};print('hidama:spike@'+','.join('['+ip['node%d'%i]+']:4500:tls' for i in (1,2,3)))")
echo "CF=$CF" >>"$OUT"
CA=$(base64 -w0 "$TLSDIR/rootCA.crt"); NCERT=$(base64 -w0 "$TLSDIR/node1.crt"); NKEY=$(base64 -w0 "$TLSDIR/node1.key")
TCERT=$(base64 -w0 "$TLSDIR/tester.crt"); TKEY=$(base64 -w0 "$TLSDIR/tester.key")
for n in 1 2 3 4 5 6; do flyctl machine update "${MID[node$n]}" -a "$APP" --env ROLE=node --env WEFT_FDB_PROCS=4 --env FDB_MEMORY=1600MiB --env FDB_STORAGE_MEMORY=512MiB --env FDB_CACHE_MEMORY=256MiB --env "FDB_CLUSTER=$CF" --env "TLS_CA=$CA" --env "TLS_CERT=$NCERT" --env "TLS_KEY=$NKEY" --yes >/dev/null 2>&1; done
for c in 1 2; do flyctl machine update "${MID[cg$c]}" -a "$APP" --env ROLE=tester --env "FDB_CLUSTER=$CF" --env "TLS_CA=$CA" --env "TLS_CERT=$TCERT" --env "TLS_KEY=$TKEY" --yes >/dev/null 2>&1; done
N1=${MID[node1]}
FC="fdbcli --tls-certificate-file /etc/fdbtls/cert.pem --tls-key-file /etc/fdbtls/key.pem --tls-ca-file /etc/fdbtls/ca.pem --tls-verify-peers Check.Valid=1,Subject.OU=hidama-fdb-spike"
ssh(){ flyctl ssh console -a "$APP" --machine "$1" -C "sh -c '$2'" 2>&1 | grep -vE '^Connecting|WARNING|Update avail'; }
for i in $(seq 1 20); do s=$(ssh "$N1" "$FC --exec \"status minimal\"" | tail -1); echo "wait $i: $s" >>"$OUT"; echo "$s"|grep -qiE 'unavailable|available|not configured' && break; sleep 6; done
echo "configure: $(ssh "$N1" "$FC --exec 'configure new triple memory'" | tail -1)" >>"$OUT"
GEN=$(base64 -w0 "$HERE/mmo_gen.py")
for c in 1 2; do ssh "${MID[cg$c]}" "echo $GEN | base64 -d > /tmp/mmo.py; apt-get update -qq >/dev/null 2>&1; apt-get install -y -qq python3-pip >/dev/null 2>&1; pip install -q --break-system-packages foundationdb==7.4.10 >/dev/null 2>&1" >/dev/null 2>&1 & done
wait
echo "=== COMMIT-PROXY SLOPE (MMO load: 2 clients x 2procs x 100thr = 400 VR players, flat-out 8s) ===" >>"$OUT"
for PX in 1 2 4; do
  ssh "$N1" "$FC --exec 'configure commit_proxies=$PX grv_proxies=1 resolvers=$PX logs=$PX'" >/dev/null 2>&1
  sleep 14
  REC=$(ssh "$N1" "$FC --exec 'status json'" | python3 -c "import json,sys
try:
 c=json.load(sys.stdin)['cluster']; r={}
 for p in c['processes'].values():
  for ro in p.get('roles',[]): r[ro['role']]=r.get(ro['role'],0)+1
 print({k:r[k] for k in ('commit_proxy','resolver','log','storage') if k in r})
except: print('?')")
  for c in 1 2; do ( ssh "${MID[cg$c]}" ". /etc/fdbtls/env; python3 /tmp/mmo.py 2 100 8 $c" 2>&1 | grep '^players=' > "$SP/mmo_$c.out" ) & done
  sleep 4
  LIM=$(ssh "$N1" "$FC --exec 'status json'" | python3 -c "import json,sys
try: print(json.load(sys.stdin)['cluster']['qos'].get('performance_limited_by',{}).get('name'))
except: print('?')")
  CPU=$(flyctl machine list -a "$APP" >/dev/null 2>&1; for n in 1 2 3; do echo -n "n$n=$(ssh ${MID[node$n]} "cat /proc/loadavg" | awk '{print $1}') "; done)
  wait
  TOT=$(cat "$SP"/mmo_*.out | grep -oE 'commits/s=[0-9]+' | cut -d= -f2 | paste -sd+ | bc)
  P99=$(cat "$SP"/mmo_*.out | grep -oE 'p99=[0-9.]+' | head -1)
  RF=$(cat "$SP"/mmo_*.out | grep -oE 'retry_frac=[0-9.]+' | head -1)
  echo "PX=$PX recruited=$REC | AGG commits/s=$TOT $P99 $RF | limited_by=$LIM | node load1: $CPU" >>"$OUT"
  rm -f "$SP"/mmo_*.out
done
echo "=== TEARDOWN ===" >>"$OUT"
flyctl apps destroy "$APP" --yes >>"$OUT" 2>&1
echo "apps left: $(flyctl apps list 2>&1 | grep -c hidama)" >>"$OUT"
shred -u "$SP/flytok" 2>/dev/null || rm -f "$SP/flytok"
cat "$OUT"

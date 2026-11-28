#!/usr/bin/env bash
# Regression suite: tests/run/*.zl compare stdout with *.out (and exit code / defect code
# when declared); tests/check/*.zl compare the set of diagnostic codes with `-- expect-codes:`.
set -uo pipefail
cd "$(dirname "$0")/.."
ZL=./bin/zl
pass=0; fail=0
# zones come from fixtures (tests/zoneinfo), not the host's database, so outputs are stable
export ZONEINFO="$PWD/tests/zoneinfo"
# Differential: every program runs on the bytecode VM and on the T0 reference evaluator,
# and both must produce the golden output (spec §15: T0 is the oracle).
for f in tests/run/*.zl; do
  want_exit=$(grep -oP '^-- expect-exit: \K\d+' "$f" || echo 0)
  want_defect=$(grep -oP '^-- expect-defect: \K\S+' "$f" || true)
  want_stderr=$(grep -oP '^-- expect-stderr: \K.*' "$f" || true)
  run_args=$(grep -oP '^-- run-args: \K.*' "$f" || true)
  run_env=$(grep -oP '^-- env: \K.*' "$f" || true) # `K=V ...` for this test only
  engines=$(grep -oP '^-- engines: \K.*' "$f" || echo "vm t0")
  for eng in $engines; do
    out=$(env $run_env $ZL run "$f" --engine $eng $run_args 2>/tmp/zl_stderr); code=$?
    ok=1
    [[ "$code" == "$want_exit" ]] || ok=0
    [[ "$out" == "$(cat "${f%.zl}.out")" ]] || ok=0
    if [[ -n "$want_defect" ]]; then grep -q "defect\[$want_defect\]" /tmp/zl_stderr || ok=0; fi
    if [[ -n "$want_stderr" ]]; then grep -qF -- "$want_stderr" /tmp/zl_stderr || ok=0; fi
    if [[ $ok == 1 ]]; then pass=$((pass+1)); echo "PASS $f [$eng]"; else fail=$((fail+1)); echo "FAIL $f [$eng] (exit $code)"; diff <(echo "$out") "${f%.zl}.out" | head -10; head -5 /tmp/zl_stderr; fi
  done
done
for f in tests/check/*.zl; do
  want=$(grep -oP '^-- expect-codes: \K.*' "$f" | tr ' ' '\n' | sort -u | tr '\n' ' ')
  got=$($ZL check "$f" --json | grep -oP '"code":"\KZ\d+' | sort -u | tr '\n' ' ')
  if [[ "$want" == "$got" ]]; then pass=$((pass+1)); echo "PASS $f"; else fail=$((fail+1)); echo "FAIL $f: want [$want] got [$got]"; fi
done
for f in examples/*.zl; do
  if $ZL check "$f" >/dev/null 2>&1; then pass=$((pass+1)); echo "PASS $f (checks)"; else fail=$((fail+1)); echo "FAIL $f (checks)"; fi
done
# docs must not lie: the README's first example and the idiom guide's tests must work
readme=$(mktemp --suffix=.zl)
awk '/^```$/{n++; next} n==1' README.md > "$readme"
if [[ "$($ZL run "$readme" 2>&1)" == "Hello, Ada" ]]; then pass=$((pass+1)); echo "PASS README example"; else fail=$((fail+1)); echo "FAIL README example"; fi
rm -f "$readme"
for eng in vm t0; do
  if $ZL test examples/idioms.zl --engine $eng >/dev/null 2>&1; then pass=$((pass+1)); echo "PASS examples/idioms.zl (tests) [$eng]"; else fail=$((fail+1)); echo "FAIL examples/idioms.zl (tests) [$eng]"; fi
done
for eng in vm t0; do
  if [[ "$($ZL run examples/orders.zl --engine $eng)" == "$(cat examples/orders.out)" ]] && $ZL test examples/orders.zl --engine $eng >/dev/null; then pass=$((pass+1)); echo "PASS spec §19 orders [$eng]"; else fail=$((fail+1)); echo "FAIL spec §19 orders [$eng]"; fi
done
for f in examples/*.zl; do
  if [[ "$($ZL run "$f" 2>&1)" == "$($ZL run "$f" --engine t0 2>&1)" ]]; then pass=$((pass+1)); echo "PASS $f (vm == t0)"; else fail=$((fail+1)); echo "FAIL $f (vm != t0)"; fi
done
# the language server answers a scripted session (spec §13.7)
if python3 tests/lsp_session.py >/dev/null 2>&1; then pass=$((pass+1)); echo "PASS zl lsp session"; else fail=$((fail+1)); echo "FAIL zl lsp session"; fi
# the REPL's memory stays flat over many inputs (registers 165, 166)
if out=$(python3 tests/repl_memory.py 2>&1); then pass=$((pass+1)); echo "PASS zl repl memory flat"; else fail=$((fail+1)); echo "FAIL zl repl memory: $out"; fi
# a language server's memory stays flat while a document is edited (register 165)
if out=$(python3 tests/lsp_memory.py 2>&1); then pass=$((pass+1)); echo "PASS zl lsp memory flat"; else fail=$((fail+1)); echo "FAIL zl lsp memory: $out"; fi
# record/replay (spec §6.6): a run's host inputs are recorded with --trace and fed back with
# --replay, which must reproduce the output exactly
# (child processes too: their output, and when each fiber waited and resumed)
for rp in io spawn spawn_pipes net_tcp http; do
  rp_args=$(grep -oP '^-- run-args: \K.*' tests/run/$rp.zl || true)
  rp_trace=$(mktemp --suffix=.jsonl)
  if $ZL run tests/run/$rp.zl --trace "$rp_trace" $rp_args >/dev/null 2>&1 && [[ "$($ZL run tests/run/$rp.zl --replay "$rp_trace" $rp_args 2>&1)" == "$(cat tests/run/$rp.out)" ]]; then pass=$((pass+1)); echo "PASS record/replay ($rp.zl)"; else fail=$((fail+1)); echo "FAIL record/replay ($rp.zl)"; fi
  rm -f "$rp_trace"
done
# embedding: the C host's output is golden
if [[ -x bin/embed_host ]]; then
  if [[ "$(bin/embed_host)" == "$(cat examples/embed/host.out)" ]]; then pass=$((pass+1)); echo "PASS embed host (C ABI)"; else fail=$((fail+1)); echo "FAIL embed host"; diff <(bin/embed_host) examples/embed/host.out | head; fi
fi

if [[ -x bin/embed_values ]]; then
  if [[ "$(bin/embed_values)" == "$(cat examples/embed/values.out)" ]] && [[ "$(ZVM_GC_STRESS=1 bin/embed_values)" == "$(cat examples/embed/values.out)" ]]; then pass=$((pass+1)); echo "PASS embed rich values"; else fail=$((fail+1)); echo "FAIL embed rich values"; diff <(bin/embed_values) examples/embed/values.out | head; fi
fi

if [[ -x bin/embed_waithandle ]]; then
  if [[ "$(bin/embed_waithandle)" == "$(cat examples/embed/waithandle.out)" ]]; then pass=$((pass+1)); echo "PASS embed wait handle"; else fail=$((fail+1)); echo "FAIL embed wait handle"; bin/embed_waithandle | head -3; fi
fi

if [[ -x bin/embed_migrate ]]; then
  if [[ "$(bin/embed_migrate)" == "$(cat examples/embed/migrate.out)" ]]; then pass=$((pass+1)); echo "PASS embed state migration"; else fail=$((fail+1)); echo "FAIL embed state migration"; diff <(bin/embed_migrate) examples/embed/migrate.out | head; fi
fi
if [[ -x bin/embed_migrate_variants ]]; then
  # variants (register 145): source reloads, then the same migration between two images
  vdir=$(mktemp -d)
  $ZL build examples/embed/image/shapes.zl -o "$vdir/s1.zbc" >/dev/null && $ZL build examples/embed/image/shapes_v2.zl -o "$vdir/s2.zbc" >/dev/null
  if [[ "$(bin/embed_migrate_variants "$vdir/s1.zbc" "$vdir/s2.zbc")" == "$(cat examples/embed/migrate_variants.out)" ]] && [[ "$(ZVM_GC_STRESS=1 bin/embed_migrate_variants "$vdir/s1.zbc" "$vdir/s2.zbc")" == "$(cat examples/embed/migrate_variants.out)" ]]; then pass=$((pass+1)); echo "PASS embed variant migration"; else fail=$((fail+1)); echo "FAIL embed variant migration"; diff <(bin/embed_migrate_variants "$vdir/s1.zbc" "$vdir/s2.zbc") examples/embed/migrate_variants.out | head; fi
  rm -rf "$vdir"
fi
if [[ -x bin/embed_escaped ]]; then
  if [[ "$(bin/embed_escaped)" == "$(cat examples/embed/escaped.out)" ]]; then pass=$((pass+1)); echo "PASS embed escaped continuations (zl_destroy)"; else fail=$((fail+1)); echo "FAIL embed escaped continuations"; diff <(bin/embed_escaped) examples/embed/escaped.out | head; fi
fi
if [[ -x bin/embed_upgrade ]]; then
  if [[ "$(bin/embed_upgrade)" == "$(cat examples/embed/upgrade.out)" ]]; then pass=$((pass+1)); echo "PASS embed upgrade of a suspended fiber"; else fail=$((fail+1)); echo "FAIL embed upgrade"; diff <(bin/embed_upgrade) examples/embed/upgrade.out | head; fi
fi
if [[ -x bin/embed_sampler ]]; then
  if [[ "$(bin/embed_sampler)" == "$(cat examples/embed/sampler.out)" ]]; then pass=$((pass+1)); echo "PASS embed sampler (per-VM profiling)"; else fail=$((fail+1)); echo "FAIL embed sampler"; diff <(bin/embed_sampler) examples/embed/sampler.out | head; fi
fi
if [[ -x bin/embed_budget ]]; then
  if [[ "$(bin/embed_budget)" == "$(cat examples/embed/budget.out)" ]] && [[ "$(ZVM_GC_STRESS=1 bin/embed_budget)" == "$(cat examples/embed/budget.out)" ]]; then pass=$((pass+1)); echo "PASS embed step budgets (preemption)"; else fail=$((fail+1)); echo "FAIL embed step budgets"; diff <(bin/embed_budget) examples/embed/budget.out | head; fi
fi
if [[ -x bin/embed_image ]]; then
  idir=$(mktemp -d)
  $ZL build examples/embed/image/plugin.zl -o "$idir/v1.zbc" >/dev/null && $ZL build examples/embed/image/plugin_v2.zl -o "$idir/v2.zbc" >/dev/null
  if [[ "$(bin/embed_image "$idir/v1.zbc" "$idir/v2.zbc")" == "$(cat examples/embed/image.out)" ]]; then pass=$((pass+1)); echo "PASS embed images (zl_load_image)"; else fail=$((fail+1)); echo "FAIL embed images"; diff <(bin/embed_image "$idir/v1.zbc" "$idir/v2.zbc") examples/embed/image.out | head; fi
  # the same host linked against libzlrt, the runtime without the compiler (register 150)
  if [[ -x bin/embed_image_rt ]]; then
    if [[ "$(bin/embed_image_rt "$idir/v1.zbc" "$idir/v2.zbc")" == "$(cat examples/embed/image.out)" ]] && [[ "$(bin/embed_rt_only)" == "$(cat examples/embed/rt_only.out)" ]]; then pass=$((pass+1)); echo "PASS embed images on libzlrt"; else fail=$((fail+1)); echo "FAIL embed images on libzlrt"; fi
  fi
  rm -rf "$idir"
fi
if [[ -x bin/embed_isolates ]]; then
  if [[ "$(bin/embed_isolates)" == "$(cat examples/embed/isolates.out)" ]]; then pass=$((pass+1)); echo "PASS embed isolates"; else fail=$((fail+1)); echo "FAIL embed isolates"; diff <(bin/embed_isolates) examples/embed/isolates.out | head; fi
fi
if [[ -x bin/embed_reclaim ]]; then
  if [[ "$(bin/embed_reclaim)" == "$(cat examples/embed/reclaim.out)" ]] && [[ "$(ZVM_GC_STRESS=1 bin/embed_reclaim)" == "$(cat examples/embed/reclaim.out)" ]]; then pass=$((pass+1)); echo "PASS embed reclamation of generations"; else fail=$((fail+1)); echo "FAIL embed reclamation"; diff <(bin/embed_reclaim) examples/embed/reclaim.out | head; fi
fi
if [[ -x bin/embed_reorder ]]; then
  if [[ "$(bin/embed_reorder)" == "$(cat examples/embed/reorder.out)" ]] && [[ "$(ZVM_GC_STRESS=1 bin/embed_reorder)" == "$(cat examples/embed/reorder.out)" ]]; then pass=$((pass+1)); echo "PASS embed constructor reorder across reloads"; else fail=$((fail+1)); echo "FAIL embed constructor reorder"; diff <(bin/embed_reorder) examples/embed/reorder.out | head; fi
fi
if [[ -x bin/embed_loop ]]; then
  if [[ "$(bin/embed_loop)" == "$(cat examples/embed/loop.out)" ]]; then pass=$((pass+1)); echo "PASS embed host-driven loop"; else fail=$((fail+1)); echo "FAIL embed host-driven loop"; fi
fi

# standard input (spec §20.2): a piped stream, both engines; stderr stays out of stdout
for eng in vm t0; do
  got=$(printf 'a\nb\r\nc' | $ZL run tests/io/stdin.zl --engine $eng 2>/tmp/zl_stdin_err)
  if [[ "$got" == "$(cat tests/io/stdin.out)" ]] && grep -qx "starting" /tmp/zl_stdin_err; then pass=$((pass+1)); echo "PASS stdin and stderr [$eng]"; else fail=$((fail+1)); echo "FAIL stdin and stderr [$eng]"; fi
done
# signals (spec §20.1): one SIGINT/SIGTERM cancels with cleanups and exits 128 + the signal
for eng in vm t0; do
  for t in "signal_busy INT 130 busy" "signal_wait TERM 143 waiting"; do
    set -- $t
    out=$(mktemp)
    $ZL run --allow +Process tests/io/$1.zl --engine $eng > "$out" 2>&1 &
    pid=$!
    for _ in $(seq 100); do grep -qx "$4" "$out" && break; sleep 0.05; done
    kill -$2 $pid
    wait $pid; code=$?
    if [[ $code == $3 ]] && [[ "$(cat "$out")" == "$(printf '%s\ncleanup ran' "$4")" ]]; then pass=$((pass+1)); echo "PASS $1 SIG$2 [$eng]"; else fail=$((fail+1)); echo "FAIL $1 SIG$2 [$eng] (status $code)"; cat "$out"; fi
    rm -f "$out"
  done
done
# a script that takes signals over with Signal.next gets them as values (spec §20.1)
for eng in vm t0; do
  out=$(mktemp)
  $ZL run --allow +Signal tests/io/signal_next.zl --engine $eng > "$out" 2>&1 &
  pid=$!
  for _ in $(seq 100); do grep -qx "ready" "$out" && break; sleep 0.05; done
  kill -USR1 $pid; sleep 0.1; kill -USR1 $pid; sleep 0.1; kill -TERM $pid
  wait $pid; code=$?
  if [[ $code == 0 ]] && [[ "$(cat "$out")" == "$(printf 'ready\nreload\nreload\ndraining\ncleanup ran')" ]]; then pass=$((pass+1)); echo "PASS Signal.next [$eng]"; else fail=$((fail+1)); echo "FAIL Signal.next [$eng] (status $code)"; cat "$out"; fi
  rm -f "$out"
done
denied=$($ZL run tests/io/signal_next.zl 2>&1); code=$?
if [[ $code == 4 ]] && grep -q "allow +Signal" <<<"$denied"; then pass=$((pass+1)); echo "PASS Signal needs a named grant"; else fail=$((fail+1)); echo "FAIL Signal needs a named grant"; fi
# one `+` makes the whole --allow list additive: Console stays granted
allowf=$(mktemp --suffix=.zl); printf 'fn main()\n    print("hi")\nend\n' > "$allowf"
mixed=$($ZL run --allow +Net,Process "$allowf" 2>&1); rm -f "$allowf"
if [[ "$mixed" == "hi" ]]; then pass=$((pass+1)); echo "PASS --allow +A,B is additive"; else fail=$((fail+1)); echo "FAIL --allow +A,B is additive"; echo "$mixed"; fi
# TLS against `openssl s_server` with a throwaway CA, when the openssl tool is available
if command -v openssl >/dev/null 2>&1; then
  tdir=$(mktemp -d)
  openssl req -x509 -newkey rsa:2048 -nodes -keyout "$tdir/ca.key" -out "$tdir/ca.pem" -days 2 -subj "/CN=zl test CA" 2>/dev/null
  openssl req -newkey rsa:2048 -nodes -keyout "$tdir/srv.key" -out "$tdir/srv.csr" -subj "/CN=localhost" 2>/dev/null
  printf 'subjectAltName=DNS:localhost\nbasicConstraints=CA:FALSE\n' > "$tdir/ext.cnf"
  openssl x509 -req -in "$tdir/srv.csr" -CA "$tdir/ca.pem" -CAkey "$tdir/ca.key" -CAcreateserial -out "$tdir/srv.pem" -days 2 -extfile "$tdir/ext.cnf" 2>/dev/null
  tport=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')
  openssl s_server -accept "$tport" -cert "$tdir/srv.pem" -key "$tdir/srv.key" -www -quiet >/dev/null 2>&1 &
  tpid=$!
  for _ in $(seq 50); do (exec 3<>/dev/tcp/127.0.0.1/$tport) 2>/dev/null && break; sleep 0.1; done
  for eng in vm t0; do
    got=$(ZL_TLS_PORT=$tport SSL_CERT_FILE="$tdir/ca.pem" $ZL run --allow +Net tests/io/tls.zl --engine $eng 2>&1)
    if [[ "$got" == "$(printf 'https 200\nSome(true)\nrefused: true')" ]]; then pass=$((pass+1)); echo "PASS TLS [$eng]"; else fail=$((fail+1)); echo "FAIL TLS [$eng]"; echo "$got" | head -5; fi
  done
  # without the throwaway CA the certificate is not trusted
  got=$(ZL_TLS_PORT=$tport SSL_CERT_FILE=/dev/null $ZL run --allow +Net tests/io/tls.zl 2>&1)
  if grep -q 'TlsFailed("localhost: certificate verification failed' <<<"$got"; then pass=$((pass+1)); echo "PASS TLS untrusted"; else fail=$((fail+1)); echo "FAIL TLS untrusted"; echo "$got" | head -3; fi
  kill $tpid 2>/dev/null; wait $tpid 2>/dev/null
  # TLS options: ALPN, private roots, mutual TLS, peer certificates, in both engines
  openssl req -newkey rsa:2048 -nodes -keyout "$tdir/cli.key" -out "$tdir/cli.csr" -subj "/O=Acme/CN=client one" 2>/dev/null
  openssl x509 -req -in "$tdir/cli.csr" -CA "$tdir/ca.pem" -CAkey "$tdir/ca.key" -CAcreateserial -out "$tdir/cli.pem" -days 2 2>/dev/null
  for eng in vm t0; do
    got=$(ZL_TLS_CA="$tdir/ca.pem" ZL_TLS_CERT="$tdir/srv.pem" ZL_TLS_KEY="$tdir/srv.key" ZL_TLS_CLIENT_CERT="$tdir/cli.pem" ZL_TLS_CLIENT_KEY="$tdir/cli.key" SSL_CERT_FILE=/dev/null timeout 20 $ZL run --allow +Net tests/io/tls_options.zl --engine $eng 2>&1)
    if [[ "$got" == "$(cat tests/io/tls_options.out)" ]]; then pass=$((pass+1)); echo "PASS TLS options [$eng]"; else fail=$((fail+1)); echo "FAIL TLS options [$eng]"; diff <(echo "$got") tests/io/tls_options.out | head -5; fi
  done
  # ALPN with openssl on the other side: s_client against zl's server, zl's client against s_server
  ZL_TLS_CA="$tdir/ca.pem" ZL_TLS_CERT="$tdir/srv.pem" ZL_TLS_KEY="$tdir/srv.key" $ZL run --allow +Net tests/io/tls_alpn_serve.zl > "$tdir/aport" 2>&1 &
  apid=$!
  for _ in $(seq 50); do [[ -s "$tdir/aport" ]] && break; sleep 0.1; done
  agot=$(echo | timeout 10 openssl s_client -connect "127.0.0.1:$(head -1 "$tdir/aport")" -servername localhost -CAfile "$tdir/ca.pem" -alpn "spdy/3,h2" 2>/dev/null | grep -a "ALPN protocol")
  kill $apid 2>/dev/null; wait $apid 2>/dev/null
  if [[ "$agot" == "ALPN protocol: h2" ]]; then pass=$((pass+1)); echo "PASS ALPN with openssl s_client"; else fail=$((fail+1)); echo "FAIL ALPN with openssl s_client: $agot"; fi
  # HTTP/2: zl's sessions against zl's server in both engines, then curl (nghttp2) against it
  for eng in vm t0; do
    got=$(ZL_TLS_CA="$tdir/ca.pem" ZL_TLS_CERT="$tdir/srv.pem" ZL_TLS_KEY="$tdir/srv.key" timeout 120 $ZL run --allow +Net tests/io/h2_client.zl --engine $eng 2>&1)
    if [[ "$got" == "$(cat tests/io/h2_client.out)" ]]; then pass=$((pass+1)); echo "PASS HTTP/2 sessions [$eng]"; else fail=$((fail+1)); echo "FAIL HTTP/2 sessions [$eng]"; diff <(echo "$got") tests/io/h2_client.out | head -5; fi
  done
  if curl --version 2>/dev/null | grep -q nghttp2; then
    ZL_TLS_CERT="$tdir/srv.pem" ZL_TLS_KEY="$tdir/srv.key" $ZL run --allow +Net tests/io/h2_serve.zl > "$tdir/h2ports" 2>&1 &
    hpid=$!
    for _ in $(seq 50); do [[ $(wc -l < "$tdir/h2ports") -ge 2 ]] && break; sleep 0.1; done
    hp1=$(sed -n 1p "$tdir/h2ports"); hp2=$(sed -n 2p "$tdir/h2ports")
    hc="curl -s --max-time 20 --http2 --cacert $tdir/ca.pem"
    h2got=$( { $hc "https://localhost:$hp1/hello" -w ' %{http_version}\n'
      $hc -d 'posted' "https://localhost:$hp1/echo" -w ' %{http_version}\n'
      $hc "https://localhost:$hp1/big" -o /dev/null -w 'big %{size_download} %{http_version}\n'
      $hc "https://localhost:$hp1/stream" -w '%{http_version}\n'
      curl -s --max-time 10 --http1.1 --cacert "$tdir/ca.pem" "https://localhost:$hp1/hello" -w ' %{http_version}\n'
      curl -s --max-time 10 --http2-prior-knowledge "http://127.0.0.1:$hp2/hello" -w ' %{http_version}\n'
      $hc --parallel --parallel-max 20 $(for _ in $(seq 20); do echo "https://localhost:$hp1/big"; done) $(for _ in $(seq 20); do echo "-o /dev/null"; done) -w '%{http_code} %{size_download}\n' | sort | uniq -c | sed 's/^ *//'
    } 2>&1 )
    kill $hpid 2>/dev/null; wait $hpid 2>/dev/null
    h2want=$(printf 'hello over h2 2\ngot 6 bytes: posted 2\nbig 300000 2\npart 0\npart 1\npart 2\npart 3\npart 4\n2\nhello over h2 1.1\nhello over h2 2\n20 200 300000')
    if [[ "$h2got" == "$h2want" ]]; then pass=$((pass+1)); echo "PASS HTTP/2 server with curl"; else fail=$((fail+1)); echo "FAIL HTTP/2 server with curl"; diff <(echo "$h2got") <(echo "$h2want") | head -8; fi
  fi
  # a TLS server: zl's own client against it in both engines, then openssl s_client
  for eng in vm t0; do
    got=$(ZL_TLS_CERT="$tdir/srv.pem" ZL_TLS_KEY="$tdir/srv.key" SSL_CERT_FILE="$tdir/ca.pem" timeout 20 $ZL run --allow +Net tests/io/tls_server.zl --engine $eng 2>&1)
    want=$(printf '200 secure /hello\nplain: None\nsecure /again\nSome("got over tls")\nthe certificate is PEM text, not a file name: read it first (Fs.read("cert.pem"))\ntrue')
    if [[ "$got" == "$want" ]]; then pass=$((pass+1)); echo "PASS TLS server [$eng]"; else fail=$((fail+1)); echo "FAIL TLS server [$eng]"; echo "$got" | head -8; fi
  done
  ZL_TLS_CERT="$tdir/srv.pem" ZL_TLS_KEY="$tdir/srv.key" $ZL run --allow +Net tests/io/tls_serve.zl > "$tdir/port" 2>&1 &
  spid=$!
  for _ in $(seq 50); do [[ -s "$tdir/port" ]] && break; sleep 0.1; done
  got=$(printf 'GET /x HTTP/1.0\r\n\r\n' | timeout 10 openssl s_client -connect "127.0.0.1:$(cat "$tdir/port")" -servername localhost -verify_return_error -CAfile "$tdir/ca.pem" -quiet 2>/dev/null)
  if grep -q '^HTTP/1.1 200' <<<"$got" && [[ "$got" == *"hello /x" ]]; then pass=$((pass+1)); echo "PASS TLS server with openssl s_client"; else fail=$((fail+1)); echo "FAIL TLS server with openssl s_client"; echo "$got" | head -5; fi
  kill $spid 2>/dev/null; wait $spid 2>/dev/null
  rm -rf "$tdir"
fi
# profiling (spec §20.5): collapsed stacks with time samples and `[alloc]` samples
prof=$(mktemp --suffix=.folded)
if $ZL run tests/io/profile.zl --profile "$prof" --profile-alloc 64K >/dev/null 2>&1 && grep -q '^main' "$prof" && grep -q '^\[alloc\];main' "$prof" && awk '{ if ($NF !~ /^[0-9]+$/) exit 1 }' "$prof"; then pass=$((pass+1)); echo "PASS profile"; else fail=$((fail+1)); echo "FAIL profile"; head -3 "$prof"; fi
# the same on the reference evaluator, whose stacks come from its continuation
if $ZL run --engine t0 tests/io/profile.zl --profile "$prof" --profile-alloc 64K >/dev/null 2>&1 && grep -q '^main;fib;fib' "$prof" && grep -q '^\[alloc\];main' "$prof" && awk '{ if ($NF !~ /^[0-9]+$/) exit 1 }' "$prof"; then pass=$((pass+1)); echo "PASS profile (t0)"; else fail=$((fail+1)); echo "FAIL profile (t0)"; head -3 "$prof"; fi
rm -f "$prof"
# a zone is a traced input (binary bytes, hex in the trace): replay needs no zone database
tzt=$(mktemp --suffix=.jsonl)
if $ZL run --trace "$tzt" tests/run/time_zones.zl >/dev/null 2>&1 && [[ "$(ZONEINFO=/nonexistent $ZL run --replay "$tzt" tests/run/time_zones.zl 2>&1)" == "$(cat tests/run/time_zones.out)" ]]; then pass=$((pass+1)); echo "PASS zone replay"; else fail=$((fail+1)); echo "FAIL zone replay"; fi
rm -f "$tzt"
# zl repl (spec §20.4): a session that grows one input at a time, published through reload
if [[ "$($ZL repl < tests/io/repl.in 2>&1)" == "$(cat tests/io/repl.out)" ]]; then pass=$((pass+1)); echo "PASS zl repl"; else fail=$((fail+1)); echo "FAIL zl repl"; diff <($ZL repl < tests/io/repl.in 2>&1) tests/io/repl.out | head; fi
if [[ "$($ZL repl --json < tests/io/repl_json.in)" == "$(cat tests/io/repl_json.out)" ]]; then pass=$((pass+1)); echo "PASS zl repl --json"; else fail=$((fail+1)); echo "FAIL zl repl --json"; fi
# self-contained executables (spec §20.6): the runtime plus the image, arguments to the program
exe=$(mktemp)
exedir=$(mktemp -d)
if $ZL build --exe -o "$exedir/args_help" tests/run/args_help.zl >/dev/null && [[ "$("$exedir/args_help" --help)" == "$(cat tests/run/args_help.out)" ]]; then pass=$((pass+1)); echo "PASS zl build --exe"; else fail=$((fail+1)); echo "FAIL zl build --exe"; fi
if ! $ZL build --exe -o "$exe" tests/run/net_tcp.zl >/dev/null 2>&1 && $ZL build --exe --allow +Net -o "$exe" tests/run/net_tcp.zl >/dev/null && [[ "$("$exe")" == "$(cat tests/run/net_tcp.out)" ]]; then pass=$((pass+1)); echo "PASS zl build --exe grants"; else fail=$((fail+1)); echo "FAIL zl build --exe grants"; fi
# zlrt, the runtime without the compiler, runs images (and is the base of executables)
$ZL build tests/run/frontier.zl -o "$exe.zbc" >/dev/null
if [[ -x bin/zlrt ]] && [[ "$(bin/zlrt "$exe.zbc")" == "$(cat tests/run/frontier.out)" ]]; then pass=$((pass+1)); echo "PASS zlrt"; else fail=$((fail+1)); echo "FAIL zlrt"; fi
# an image with a `#!` line runs directly (`zl app.zbc`)
$ZL build tests/run/frontier.zl -o "$exe.zbc" >/dev/null && { printf '#!/usr/bin/env zl\n'; cat "$exe.zbc"; } > "$exe.sh.zbc"
if [[ "$($ZL "$exe.sh.zbc")" == "$(cat tests/run/frontier.out)" ]]; then pass=$((pass+1)); echo "PASS shebang image"; else fail=$((fail+1)); echo "FAIL shebang image"; fi
rm -f "$exe" "$exe.zbc" "$exe.sh.zbc"
rm -rf "$exedir"
# packages (spec §20.6): a path dependency, and a url dependency added, locked, fetched, verified
pk=$(mktemp -d)
mkdir -p "$pk/src/mathx-1.2" "$pk/app" "$pk/www" "$pk/shared"
printf 'export({\n    name: "mathx",\n    version: "1.2.0",\n})\n' > "$pk/src/mathx-1.2/package.zl"
printf 'fn square(n: Int) -> Int\n    n * n\nend\n' > "$pk/src/mathx-1.2/ops.zl"
printf 'fn twice(s: String) -> String\n    s ++ s\nend\n' > "$pk/shared/text.zl"
(cd "$pk/src" && tar czf "$pk/www/mathx-1.2.tar.gz" mathx-1.2)
printf 'export({\n    name: "app",\n    version: "0.1.0",\n    deps: {\n        shared: { path: "../shared" },\n    },\n})\n' > "$pk/app/package.zl"
printf 'ops = import("mathx/ops")\ntext = import("shared/text")\n\nfn main()\n    print(ops.square(12))\n    print(text.twice("ab"))\nend\n' > "$pk/app/main.zl"
pport=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')
python3 -m http.server "$pport" --bind 127.0.0.1 --directory "$pk/www" >/dev/null 2>&1 &
ppid=$!
for _ in $(seq 50); do (exec 3<>/dev/tcp/127.0.0.1/$pport) 2>/dev/null && break; sleep 0.1; done
zlbin=$(realpath $ZL)
if (cd "$pk/app" && export ZL_CACHE="$pk/cache" ZL_CONFIG="$pk/config0" && $zlbin add "http://127.0.0.1:$pport/mathx-1.2.tar.gz" >/dev/null && grep -q '^mathx sha256-' zl.lock && [[ "$($zlbin run main.zl)" == "$(printf '144\nabab')" ]] && rm -rf "$pk/cache" && unfetched=$($zlbin run main.zl 2>&1; true) && grep -q Z0236 <<<"$unfetched" && $zlbin fetch >/dev/null && [[ "$($zlbin run main.zl)" == "$(printf '144\nabab')" ]] && sed -i 's/sha256-\([0-9a-f]\)/sha256-0\1/' package.zl && rm -rf "$pk/cache" && tampered=$($zlbin fetch 2>&1; true) && grep -q Z0237 <<<"$tampered"); then pass=$((pass+1)); echo "PASS packages"; else fail=$((fail+1)); echo "FAIL packages"; fi
# package trust (register 158): a publisher key pinned with `--key` needs a good signature
# (Z0243 otherwise), and a url whose content changed since its first fetch is refused (Z0244)
mkdir -p "$pk/signed" "$pk/www2"
if (cd "$pk/signed" && export ZL_CACHE="$pk/cache2" ZL_CONFIG="$pk/config" && pub=$($zlbin key new "$pk/release.key") && $zlbin sign "$pk/www/mathx-1.2.tar.gz" --key "$pk/release.key" >/dev/null && $zlbin add "http://127.0.0.1:$pport/mathx-1.2.tar.gz" --key "$pub" >/dev/null && grep -q "key: \"$pub\"" package.zl && other=$($zlbin key new "$pk/other.key") && $zlbin sign "$pk/www/mathx-1.2.tar.gz" --key "$pk/other.key" >/dev/null && rm -rf "$pk/cache2" && badsig=$($zlbin fetch 2>&1; true) && grep -q Z0243 <<<"$badsig" && printf 'changed' > "$pk/www/mathx-1.2.tar.gz" && changed=$($zlbin add "http://127.0.0.1:$pport/mathx-1.2.tar.gz" --name again 2>&1; true) && grep -q Z0244 <<<"$changed"); then pass=$((pass+1)); echo "PASS package signatures and first-use log"; else fail=$((fail+1)); echo "FAIL package signatures and first-use log"; fi
kill $ppid 2>/dev/null; wait $ppid 2>/dev/null
rm -rf "$pk"
# local time (spec §20.2): the host's offsets, daylight saving included
for eng in vm t0; do
  if [[ "$(TZ=Europe/Berlin $ZL run tests/io/local_time.zl --engine $eng)" == "$(printf '2026-01-15 13:00 +0100\n14:00 +0200\n13')" ]]; then pass=$((pass+1)); echo "PASS local time [$eng]"; else fail=$((fail+1)); echo "FAIL local time [$eng]"; fi
done
# the checker answers malformed programs with diagnostics, never a crash (a fixed-seed sample)
# differential fuzz (VM against T0) over generated programs, which are well-typed by
# construction: an ill-typed one is a checker or parser regression, not noise
gf=$(python3 tests/fuzz.py 40 1 2>&1 | tail -1)
if [[ "$gf" == *" 0 mismatch, 0 skipped"* ]]; then pass=$((pass+1)); echo "PASS grammar fuzz ($gf)"; else fail=$((fail+1)); echo "FAIL grammar fuzz: $gf"; fi
if python3 tests/mutfuzz.py 60 7 >/dev/null 2>&1; then pass=$((pass+1)); echo "PASS mutation fuzz"; else fail=$((fail+1)); echo "FAIL mutation fuzz (python3 tests/mutfuzz.py 60 7)"; fi
# native extensions (spec §20.4): a C library providing a typed effect, loaded by name and path
if command -v "${CC:-cc}" >/dev/null 2>&1; then
  nlib=$(mktemp -d)
  if "${CC:-cc}" -shared -fPIC -Iinclude tests/native/mathx.c -o "$nlib/libmathx.so" 2>/dev/null && [[ "$($ZL run --allow +Native:$nlib/libmathx.so tests/native/use_mathx.zl)" == "$(printf '27\nNATIVE!')" ]]; then pass=$((pass+1)); echo "PASS native extension"; else fail=$((fail+1)); echo "FAIL native extension"; fi
  # a native operation that waits on a descriptor (register 157)
  if "${CC:-cc}" -shared -fPIC -Iinclude tests/native/pipes.c -o "$nlib/libpipes.so" 2>/dev/null && [[ "$($ZL run --allow +Native:$nlib/libpipes.so tests/native/use_pipes.zl)" == "$(printf 'writer: before writing\nreader: got hello through C\nread was called 2 times')" ]]; then pass=$((pass+1)); echo "PASS native operation that waits"; else fail=$((fail+1)); echo "FAIL native operation that waits"; fi
  # native handles as resources (register 156): closed by the program's ownership checker,
  # and not forgeable outside the descriptor
  if "${CC:-cc}" -shared -fPIC -Iinclude tests/native/counters.c -o "$nlib/libcounters.so" 2>/dev/null && [[ "$($ZL run --allow +Native:$nlib/libcounters.so tests/native/use_counters.zl)" == "$(printf '12\n101, live while open: 1\nlive at the end: 0')" ]] && forged=$($ZL run --allow +Native:$nlib/libcounters.so tests/native/forge_counter.zl 2>&1; true) && grep -q Z0452 <<<"$forged"; then pass=$((pass+1)); echo "PASS native handles as resources"; else fail=$((fail+1)); echo "FAIL native handles as resources"; fi
  rm -rf "$nlib"
fi
# the ledger's tests mock its effect with inline clauses
for eng in vm t0; do
  if $ZL test tests/run/ledger.zl --engine $eng >/dev/null 2>&1; then pass=$((pass+1)); echo "PASS ledger tests [$eng]"; else fail=$((fail+1)); echo "FAIL ledger tests [$eng]"; fi
done
# a test that raises fails, with the error and its trace
for eng in vm t0; do
  traised=$($ZL test tests/io/test_raises.zl --engine $eng 2>&1); tcode=$?
  if [[ $tcode == 1 ]] && grep -q "FAIL  raises" <<<"$traised" && grep -q "error: kaboom" <<<"$traised"; then pass=$((pass+1)); echo "PASS test raises [$eng]"; else fail=$((fail+1)); echo "FAIL test raises [$eng]"; fi
done
# Regex differential fuzz against Go's regexp (RE2), when a Go toolchain is available
if command -v go >/dev/null 2>&1; then
  oracle_dir=$(mktemp -d)
  if (cd tests/regex_oracle && go build -o "$oracle_dir/oracle" . >/dev/null 2>&1); then
    ok=1
    for seed in 1 2; do
      python3 tests/regex_oracle/fuzz.py $seed "$oracle_dir/f.zl" "$oracle_dir/oracle" | grep -q " 0 mismatches" || ok=0
      CAPS=1 python3 tests/regex_oracle/fuzz.py $seed "$oracle_dir/f.zl" "$oracle_dir/oracle" | grep -q " 0 mismatches" || ok=0
    done
    # the Pike VM alone, without the lazy DFA in front of it, must agree too
    ZL_REGEX_PIKE=1 CAPS=1 python3 tests/regex_oracle/fuzz.py 3 "$oracle_dir/f.zl" "$oracle_dir/oracle" | grep -q " 0 mismatches" || ok=0
    if [[ $ok == 1 ]]; then pass=$((pass+1)); echo "PASS regex vs Go regexp"; else fail=$((fail+1)); echo "FAIL regex vs Go regexp"; fi
  fi
  rm -rf "$oracle_dir"
fi
# the macOS and BSD code (kqueue poller and Fs.watch) type-checks, though it can't run here
if [[ -n "${ODIN:-}" ]] || command -v odin >/dev/null 2>&1; then
  oc="${ODIN:-odin}"
  if "$oc" check zlang/cli -target:darwin_arm64 >/dev/null 2>&1 && "$oc" check zlang/cli -target:freebsd_amd64 >/dev/null 2>&1; then pass=$((pass+1)); echo "PASS macOS and FreeBSD type-check"; else fail=$((fail+1)); echo "FAIL macOS/FreeBSD type-check (odin check zlang/cli -target:darwin_arm64)"; fi
  # Windows (register 167): the toolchain, the runtime and both libraries type-check
  if "$oc" check zlang/cli -target:windows_amd64 >/dev/null 2>&1 && "$oc" check zlang/rt -target:windows_amd64 >/dev/null 2>&1 && "$oc" check zlang/embed -target:windows_amd64 -no-entry-point >/dev/null 2>&1 && "$oc" check zlang/embedrt -target:windows_amd64 -no-entry-point >/dev/null 2>&1; then pass=$((pass+1)); echo "PASS Windows type-check"; else fail=$((fail+1)); echo "FAIL Windows type-check (odin check zlang/cli -target:windows_amd64)"; fi
fi
# a hole offers the fields in scope that fit, as fixes, and not its own function
hf=$($ZL check --json tests/check/hole_fields.zl 2>/dev/null)
if grep -q '"replace":"u.name"' <<<"$hf" && ! grep -q 'describe :' <<<"$hf"; then pass=$((pass+1)); echo "PASS hole candidates"; else fail=$((fail+1)); echo "FAIL hole candidates"; fi
# the prelude's precomputed call graph (register 160) matches the prelude: after editing
# std/prelude.zl, run tools/gen_prelude_graph.sh (a stale one is ignored, and checks are slower)
if $ZL internal prelude-graph-current >/dev/null 2>&1; then pass=$((pass+1)); echo "PASS prelude graph current"; else fail=$((fail+1)); echo "FAIL prelude graph stale: run tools/gen_prelude_graph.sh"; fi
# `zl diff` (spec §13.7): interface and authority changes between versions, with the users of
# each changed declaration to review
if [[ "$($ZL diff tests/diff/pricing_v1.zl tests/diff/pricing_v2.zl)" == "$(cat tests/diff/pricing.expected)" ]] && $ZL diff tests/diff/pricing_v1.zl tests/diff/pricing_v2.zl --json | grep -q '"dependents":\["total"\]'; then pass=$((pass+1)); echo "PASS zl diff"; else fail=$((fail+1)); echo "FAIL zl diff"; diff <($ZL diff tests/diff/pricing_v1.zl tests/diff/pricing_v2.zl) tests/diff/pricing.expected | head; fi
# `zl type` (and the MCP tool and LSP hover, which share it) at the positions each file lists
for f in tests/query/*.zl; do
  got=$(for q in $(grep -oP '^-- queries: \K.*' "$f"); do echo "[$q]"; $ZL type "$f:$q" 2>&1; done)
  if [[ "$got" == "$(cat "${f%.zl}.expected")" ]]; then pass=$((pass+1)); echo "PASS $f (type)"; else fail=$((fail+1)); echo "FAIL $f (type)"; diff <(echo "$got") "${f%.zl}.expected" | head; fi
done
# deferred prelude bodies (register 163) parse exactly as they do eagerly
if $ZL internal prelude-bodies >/dev/null 2>&1; then pass=$((pass+1)); echo "PASS prelude bodies deferred"; else fail=$((fail+1)); echo "FAIL prelude bodies deferred: $($ZL internal prelude-bodies 2>&1 | head -3)"; fi
# `zl sig --prelude`: every standard-library signature is inferred, whatever the program reaches
if [[ -n "$($ZL sig tests/run/vector.zl --prelude | grep '^fn List.zip : (List<a>, List<b>) -> List<(a, b)>')" ]] && ! $ZL sig tests/run/vector.zl --prelude | grep -q ': ?$'; then pass=$((pass+1)); echo "PASS zl sig --prelude"; else fail=$((fail+1)); echo "FAIL zl sig --prelude: $($ZL sig tests/run/vector.zl --prelude | grep -c ': ?$') untyped"; fi
# `zl explain` answers for every code `zl codes` lists, and refuses an unknown one
bad=$(for c in $($ZL codes | cut -d' ' -f1); do $ZL explain "$c" >/dev/null 2>&1 || echo "$c"; done)
if [[ -z "$bad" ]] && ! $ZL explain Z9999 >/dev/null 2>&1 && $ZL explain z0134 | grep -q 'price: \\\${cents}'; then pass=$((pass+1)); echo "PASS zl explain"; else fail=$((fail+1)); echo "FAIL zl explain: $bad"; fi
# `zl dis` names every instruction's operands (no raw a= b= c=) across the run tests
raw=$(for t in tests/run/*.zl; do $ZL dis "$t" 2>/dev/null | grep -l ' a=[0-9]* b=' >/dev/null && echo "$t"; done)
if [[ -z "$raw" ]]; then pass=$((pass+1)); echo "PASS zl dis"; else fail=$((fail+1)); echo "FAIL zl dis: raw operands in $raw"; fi
# signatures (spec §13): `zl sig` against golden files, what agents read to learn a program
for f in tests/sig/*.zl; do
  if [[ "$($ZL sig "$f")" == "$(cat "${f%.zl}.sig")" ]]; then pass=$((pass+1)); echo "PASS $f (sig)"; else fail=$((fail+1)); echo "FAIL $f (sig)"; diff <($ZL sig "$f") "${f%.zl}.sig" | head; fi
done
# the collector's roots: every plain run test again with a collection at every safepoint
# (ZVM_GC_STRESS), in parallel; `-- gc-stress: skip` marks the few too slow for it
gcfail=$(for t in tests/run/*.zl; do
  grep -q "^-- run-args\|^-- engines\|^-- expect-\|^-- gc-stress: skip" "$t" && continue
  [ -f "${t%.zl}.out" ] && echo "$t"
done | xargs -P "$(nproc 2>/dev/null || echo 4)" -I{} sh -c 'r=$(ZVM_GC_STRESS=1 timeout 120 '"$ZL"' run {} 2>/dev/null </dev/null); [ "$r" = "$(cat $(echo {} | sed "s/\.zl$/.out/"))" ] || echo {}')
if [[ -z "$gcfail" ]]; then pass=$((pass+1)); echo "PASS run tests under GC stress"; else fail=$((fail+1)); echo "FAIL under GC stress: $gcfail"; fi
# format strings with arguments never hold a single `{`/`}` (Odin's fmt reads them)
if python3 tests/fmt_braces.py >/dev/null; then pass=$((pass+1)); echo "PASS format braces"; else fail=$((fail+1)); echo "FAIL format braces"; python3 tests/fmt_braces.py | head -5; fi
# zl fix never changes behaviour (spec §13.1, register 100): every run test, fixed in place
# (a copy beside it, so its imports resolve), still prints its golden output
fix_changed=0; fix_bad=""
for f in tests/run/*.zl; do
  grep -q '^-- run-args:\|^-- expect-exit:\|^-- engines:' "$f" && continue
  c="tests/run/zzfixtmp_$(basename "$f")"; cp "$f" "$c"
  $ZL fix "$c" >/dev/null 2>&1
  if ! cmp -s "$f" "$c"; then
    fix_changed=$((fix_changed+1))
    diff -q <($ZL run "$c" 2>/dev/null) "${f%.zl}.out" >/dev/null || fix_bad="$fix_bad $f"
  fi
  rm -f "$c"
done
if [[ -z "$fix_bad" ]]; then pass=$((pass+1)); echo "PASS zl fix preserves behaviour ($fix_changed programs rewritten)"; else fail=$((fail+1)); echo "FAIL zl fix changed behaviour:$fix_bad"; fi
# zl fmt: messy spacing becomes the canonical form, and formatting it again changes nothing
for src in tests/fmt/*.zl; do
  fmttmp=$(mktemp --suffix=.zl); cp "$src" "$fmttmp"
  $ZL fmt "$fmttmp" >/dev/null 2>&1
  if diff -q "$fmttmp" "${src%.zl}.expected" >/dev/null && $ZL fmt "$fmttmp" --check >/dev/null 2>&1; then pass=$((pass+1)); echo "PASS zl fmt $(basename $src)"; else fail=$((fail+1)); echo "FAIL zl fmt $(basename $src)"; diff "$fmttmp" "${src%.zl}.expected" | head; fi
  rm -f "$fmttmp"
done
# zl fix: a foreign-style draft becomes idiomatic; review-level fixes are left alone
# (with a `.out`, the fixed program must also run and print it)
for draft in tests/fix/*.zl; do
  base="${draft%.zl}"; name=$(basename "$base")
  fixtmp=$(mktemp --suffix=.zl); cp "$draft" "$fixtmp"
  $ZL fix "$fixtmp" >/dev/null 2>&1
  if ! diff -q "$fixtmp" "$base.expected" >/dev/null; then
    fail=$((fail+1)); echo "FAIL zl fix $name"; diff "$fixtmp" "$base.expected" | head
  elif [ -f "$base.out" ] && ! diff -q <(if grep -q '^fn main' "$fixtmp"; then $ZL run "$fixtmp"; else $ZL test "$fixtmp"; fi 2>&1) "$base.out" >/dev/null; then
    fail=$((fail+1)); echo "FAIL zl fix $name (run)"; diff <(if grep -q '^fn main' "$fixtmp"; then $ZL run "$fixtmp"; else $ZL test "$fixtmp"; fi 2>&1) "$base.out" | head
  else
    pass=$((pass+1)); echo "PASS zl fix $name"
  fi
  rm -f "$fixtmp"
done

# ZBC: every plain run test behaves the same from a verified bytecode image
zbcdir=$(mktemp -d)
for f in tests/run/*.zl; do
  zbctmp="$zbcdir/$(basename "${f%.zl}").zbc" # the image's name is the program's (usage lines)
  grep -q "reload-with" "$f" && continue # a reload needs source
  run_args=$(grep -oP '^-- run-args: \K.*' "$f" || true)
  run_env=$(grep -oP '^-- env: \K.*' "$f" || true)
  want_exit=$(grep -oP '^-- expect-exit: \K\d+' "$f" || echo 0)
  zcode=-1
  if $ZL build "$f" -o "$zbctmp" >/dev/null 2>&1; then zout=$(env $run_env $ZL run "$zbctmp" $run_args 2>/dev/null); zcode=$?; fi
  if [[ $zcode == "$want_exit" && "$zout" == "$(cat "${f%.zl}.out")" ]]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL $f (zbc)"; fi
done
rm -rf "$zbcdir"
# images are reproducible (spec §12.1): two builds of one program are the same bytes
rdir=$(mktemp -d)
if $ZL build examples/orders.zl -o "$rdir/a.zbc" >/dev/null && $ZL build examples/orders.zl -o "$rdir/b.zbc" >/dev/null && $ZL build examples/effects.zl -o "$rdir/c.zbc" >/dev/null && $ZL build examples/effects.zl -o "$rdir/d.zbc" >/dev/null && cmp -s "$rdir/a.zbc" "$rdir/b.zbc" && cmp -s "$rdir/c.zbc" "$rdir/d.zbc"; then pass=$((pass+1)); echo "PASS reproducible images"; else fail=$((fail+1)); echo "FAIL reproducible images"; fi
rm -rf "$rdir"
# build-time values (register 152): the image carries `answer`, so it runs within a fuel bound
# that computing it from source exceeds
pdir=$(mktemp -d)
if $ZL build tests/zbc/preset.zl -o "$pdir/p.zbc" >/dev/null && [[ "$($ZL run "$pdir/p.zbc" --fuel 50000)" == "17711" ]] && ! $ZL run tests/zbc/preset.zl --fuel 50000 >/dev/null 2>&1; then pass=$((pass+1)); echo "PASS build-time top-level values"; else fail=$((fail+1)); echo "FAIL build-time top-level values"; fi
# ...but not one that depends on the running system: an image built here follows the path rules where it runs (register 168)
if $ZL build tests/zbc/path_style.zl -o "$pdir/ps.zbc" >/dev/null && [[ "$($ZL run "$pdir/ps.zbc")" == "var/log" ]] && [[ "$(ZL_PATH_STYLE=windows $ZL run "$pdir/ps.zbc")" == 'var\log' ]]; then pass=$((pass+1)); echo "PASS build leaves the path style to the running system"; else fail=$((fail+1)); echo "FAIL build-time path style"; fi
rm -rf "$pdir"
if python3 tests/zbc_fuzz.py 40 >/dev/null; then pass=$((pass+1)); echo "PASS zbc corruption fuzz"; else fail=$((fail+1)); echo "FAIL zbc corruption fuzz"; fi

# MCP server: a scripted JSON-RPC session must list the tools and run code
mcp_out=$(printf '%s\n' '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}' '{"jsonrpc":"2.0","id":2,"method":"tools/list"}' '{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"zl_run","arguments":{"source":"fn main()\n    print(6 * 7)\nend\n"}}}' | $ZL mcp)
if grep -q '"zl_check"' <<<"$mcp_out" && grep -q '42' <<<"$mcp_out"; then pass=$((pass+1)); echo "PASS zl mcp session"; else fail=$((fail+1)); echo "FAIL zl mcp session"; echo "$mcp_out" | head -5; fi
# zl_fix over MCP: a Python draft comes back as Zlang, with no errors left
fix_out=$(printf '%s\n' '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}' '{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"zl_fix","arguments":{"source":"def main():\n    xs = [3, 1, 2]\n    print(len(xs))\n"}}}' | $ZL mcp)
if grep -q 'xs.len()' <<<"$fix_out" && grep -q '\\"errors\\":0' <<<"$fix_out"; then pass=$((pass+1)); echo "PASS zl mcp zl_fix"; else fail=$((fail+1)); echo "FAIL zl mcp zl_fix"; echo "$fix_out" | head -5; fi

# the repo's own Zlang is canonical, and formatting is idempotent
for f in std/prelude.zl examples/*.zl tests/run/*.zl tests/run/*/*.zl; do
  if $ZL fmt "$f" --check >/dev/null; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL $f (not canonical: zl fmt $f)"; fi
done
echo "$pass passed, $fail failed"
[[ $fail == 0 ]]

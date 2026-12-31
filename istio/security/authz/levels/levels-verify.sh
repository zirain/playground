#!/usr/bin/env bash
# Verify levels.yaml against the applications in levels-app.yaml.
# Usage: ./levels-verify.sh            expect the policies to be enforced
#        ./levels-verify.sh baseline   expect everything to be allowed (no policies applied)
#
# Policy changes take a few seconds to reach the proxies, and requests on existing connections
# may still see the old policy, so checks are retried until WAIT seconds (default 30) have passed.
set -uo pipefail

mode=${1:-enforced}
wait=${WAIT:-30}
failed=0

for ns in sidecar sidecar-other; do
  kubectl rollout status -n "$ns" deploy/httpbin deploy/curl --timeout=60s >/dev/null || exit 1
done

deadline=$((SECONDS + wait))

request() {
  kubectl exec -n "$1" deploy/curl -c curl -- \
    curl -s -o /dev/null -m 5 -w '%{http_code}' -X "$2" "http://$3:8000$4"
}

check() {
  local from=$1 method=$2 host=$3 path=$4 expected=$5 code result=PASS
  [[ $mode == baseline ]] && expected=200
  code=$(request "$from" "$method" "$host" "$path")
  while [[ $code != "$expected" ]] && ((SECONDS < deadline)); do
    sleep 1
    code=$(request "$from" "$method" "$host" "$path")
  done
  if [[ $code != "$expected" ]]; then
    result=FAIL
    failed=1
  fi
  printf '%s  %-13s  %-4s %-26s expected=%s got=%s\n' "$result" "$from" "$method" "$host$path" "$expected" "$code"
}

check sidecar       GET  httpbin.sidecar       /get        200
check sidecar       POST httpbin.sidecar       /post       200
check sidecar       POST httpbin.sidecar       /anything   403
check sidecar       GET  httpbin.sidecar       /status/200 403
check sidecar-other GET  httpbin.sidecar       /get        403
check sidecar-other GET  httpbin.sidecar-other /get        403

exit $failed

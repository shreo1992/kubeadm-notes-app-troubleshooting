#!/usr/bin/env bash
# End-to-end check: NodePort -> kube-proxy -> flannel -> notes-app -> CoreDNS -> Redis.
# Usage: ./smoke-test.sh <node-ip> [<second-node-ip>]
set -euo pipefail

NS=notes-lab
NODE_A="${1:?usage: $0 <node-ip> [<second-node-ip>]}"
NODE_B="${2:-$NODE_A}"

kubectl -n "$NS" rollout status deploy/redis --timeout=120s
kubectl -n "$NS" rollout status deploy/notes-app --timeout=120s

NP=$(kubectl -n "$NS" get svc notes-app -o jsonpath='{.spec.ports[0].nodePort}')
echo "NodePort: $NP"

echo "== /health"
curl -fsS "http://${NODE_A}:${NP}/health"; echo

NOTE="smoke-$(date +%s)"
echo "== POST via ${NODE_B}"
curl -fsS -X POST -H 'Content-Type: application/json' \
  -d "{\"text\":\"${NOTE}\"}" "http://${NODE_B}:${NP}/notes"; echo

echo "== GET via ${NODE_A}"
curl -fsS "http://${NODE_A}:${NP}/notes" | tee /dev/stderr | grep -q "$NOTE"

echo "== Every replica reads the same Redis list"
for p in $(kubectl -n "$NS" get pods -l app=notes-app -o name); do
  out=$(kubectl -n "$NS" exec "$p" -- python -c \
    "import urllib.request;print(urllib.request.urlopen('http://localhost:5000/notes').read().decode())")
  echo "$p: $out"
  grep -q "$NOTE" <<<"$out"
done

echo "PASS"

#!/usr/bin/env bash
# Run against a fresh, disposable Lab 7 cluster.
set -euo pipefail
cd "$(dirname "$0")"
export MSYS_NO_PATHCONV=1
kube() { kubectl --context k3d-wishlist -n wishlist "$@"; }
[[ "${1:-}" =~ ^sha-[0-9a-f]{7,40}$ ]] || { echo "Usage: bash k8s/verify.sh sha-ALTERNATE"; exit 2; }
alternate=$1
original=$(kube get deployment api -o jsonpath='{.spec.template.spec.containers[0].image}')
node=$(kube get pod postgres-0 -o jsonpath='{.spec.nodeName}')
original_limit=$(kube get deployment api -o jsonpath='{.spec.template.spec.containers[0].resources.limits.memory}')
[[ "$original" != *":$alternate" && "$node" == k3d-wishlist-agent-* ]]
codes=$(mktemp)
probe_pid=
cleanup() {
  if [[ -n "$probe_pid" ]]; then kill "$probe_pid" 2>/dev/null || true; wait "$probe_pid" 2>/dev/null || true; fi
  docker start "$node" >/dev/null 2>&1 || true
  kube scale deployment/redis --replicas=1 >/dev/null 2>&1 || true
  kube set resources deployment/api -c api --limits="cpu=1,memory=$original_limit" >/dev/null 2>&1 || true
  kube set image deployment/api api="$original" >/dev/null 2>&1 || true
  rm -f "$codes"
}
trap cleanup EXIT
traffic_start() {
  echo "=== $1 ==="
  : > "$codes"
  (
    while true; do
      code=$(curl -sS -o /dev/null -w '%{http_code}' --max-time 2 \
        -H 'Host: api.wishlist.localhost' http://127.0.0.1:8080/wishlists 2>/dev/null) || true
      printf '%s\n' "${code:-000}"
      sleep 0.1
    done
  ) > "$codes" &
  probe_pid=$!
  sleep 1
}
traffic_end() {
  kill "$probe_pid" 2>/dev/null || true
  wait "$probe_pid" 2>/dev/null || true
  probe_pid=
  sort "$codes" | uniq -c
  awk '$0 !~ /^2[0-9][0-9]$/ { bad++ } END { printf "Failed requests: %d of %d\n", bad, NR }' "$codes"
}
sql() { kube exec postgres-0 -- psql -v ON_ERROR_STOP=1 -U wishlist -d wishlist -Atc "$1"; }

for ((attempt=0; attempt<40; attempt++)); do
  if kube top pods --containers; then break; fi
  sleep 5
done
kube top pods --containers
kube get deploy/api deploy/ui deploy/redis sts/postgres -o custom-columns='NAME:.metadata.name,REQUESTS:.spec.template.spec.containers[*].resources.requests,LIMITS:.spec.template.spec.containers[*].resources.limits'
sql "CREATE TABLE IF NOT EXISTS lab7_persistence (id integer PRIMARY KEY); INSERT INTO lab7_persistence VALUES (7) ON CONFLICT DO NOTHING;"
kube delete pod postgres-0 --wait=true
kube rollout status statefulset/postgres --timeout=180s
[[ "$(sql 'SELECT id FROM lab7_persistence WHERE id=7')" == 7 ]]
node=$(kube get pod postgres-0 -o jsonpath='{.spec.nodeName}')
pv=$(kube get pvc data-postgres-0 -o jsonpath='{.spec.volumeName}')
kube get pv "$pv" -o yaml

kube get deployment api -o jsonpath='{.spec.strategy.rollingUpdate}'; echo
traffic_start "Rolling update to $alternate"
# Use the same migration gate as the normal release procedure.
tag_file=app/kustomization.yaml
backup=$(mktemp)
cp "$tag_file" "$backup"
original_tag=${original##*:}
sed -i "s/$original_tag/$alternate/" "$tag_file"
release_status=0
bash up.sh || release_status=$?
cp "$backup" "$tag_file"
rm -f "$backup"
(( release_status == 0 ))
traffic_end

traffic_start "Rollback"
kube rollout undo deployment/api
kube rollout status deployment/api --timeout=180s
[[ "$(kube get deployment api -o jsonpath='{.spec.template.spec.containers[0].image}')" == "$original" ]]
echo "$original"
traffic_end

traffic_start "Delete one API replica"
pod=$(kube get pods -l component=api -o jsonpath='{.items[0].metadata.name}')
kube delete pod "$pod"
kube rollout status deployment/api --timeout=120s
traffic_end

traffic_start "Redis unavailable"
kube get pods -l component=api
kube scale deployment/redis --replicas=0
kube wait --for=delete pod -l component=redis --timeout=90s
curl -fsS -H 'Host: api.wishlist.localhost' http://127.0.0.1:8080/health
echo
sleep 10
kube get pods -l component=api
traffic_end
kube scale deployment/redis --replicas=1

traffic_start "PostgreSQL node stopped for six minutes"
docker stop "$node"
sleep 360
kube get pods -o wide
kube get nodes -o wide
traffic_end
docker start "$node"
kube wait --for=condition=Ready "node/$node" --timeout=180s
kube rollout status statefulset/postgres --timeout=180s
[[ "$(sql 'SELECT id FROM lab7_persistence WHERE id=7')" == 7 ]]
kube rollout status deployment/api --timeout=180s

traffic_start "API container memory pressure"
kube set resources deployment/api -c api --requests=cpu=100m,memory=8Mi --limits=cpu=1,memory=8Mi
kube get pods -l component=api -w --request-timeout=65s || true
kube get pods -l component=api -o custom-columns='POD:.metadata.name,RESTARTS:.status.containerStatuses[*].restartCount,LAST:.status.containerStatuses[*].lastState.terminated.reason'
kube apply -k app
kube rollout status deployment/api --timeout=180s
traffic_end

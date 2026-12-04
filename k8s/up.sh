#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
export MSYS_NO_PATHCONV=1
started=$SECONDS
context=k3d-wishlist
kube() { kubectl --context "$context" "$@"; }
if ! k3d cluster list --no-headers | awk '$1 == "wishlist" { found=1 } END { exit !found }'; then
  k3d cluster create --config cluster.yaml --wait --timeout 180s
fi
kube apply -f data/namespace.yaml
if ! kube -n wishlist get secret wishlist-secrets >/dev/null 2>&1; then
  password=$(openssl rand -hex 24)
  signing_key=$(openssl rand -hex 32)
  printf '{"apiVersion":"v1","kind":"Secret","metadata":{"name":"wishlist-secrets"},"stringData":{"DB_PASSWORD":"%s","SECRET_KEY":"%s"}}\n' "$password" "$signing_key" |
    kube -n wishlist create -f -
  unset password signing_key
fi
kube apply -k data
kube -n wishlist rollout status statefulset/postgres --timeout=180s
bundle=$(kube kustomize app)
api_image=$(printf '%s\n' "$bundle" | awk '$1 == "image:" && $2 ~ /\/wishlist-api:sha-/ {print $2}')
[[ "$api_image" =~ :sha-[0-9a-f]{7,40}$ ]]
tag=${api_image##*:}
job=wishlist-migrate-$tag
# kubectl create is atomic. If another invocation created the same job, wait on it.
if ! kube -n wishlist get job "$job" >/dev/null 2>&1; then
  kube kustomize migration |
    sed -e "s|image: ghcr.io/sarccasm/wishlist-api:sha-ab9f946$|image: $api_image|" \
      -e "s|name: wishlist-migrate$|name: $job|" |
    kube create -f - || kube -n wishlist get job "$job"
fi
for ((attempt=0; attempt<100; attempt++)); do
  result=$(kube -n wishlist get job "$job" -o 'go-template={{range .status.conditions}}{{if eq .status "True"}}{{if or (eq .type "Complete") (eq .type "Failed")}}{{.type}}{{end}}{{end}}{{end}}')
  case "$result" in
    Complete) break ;;
    Failed) kube -n wishlist logs "job/$job"; exit 1 ;;
  esac
  sleep 2
done
if [[ "$result" != Complete ]]; then
  kube -n wishlist describe job "$job"
  exit 1
fi
kube apply -k app
kube -n wishlist rollout status deployment/api --timeout=180s
kube -n wishlist rollout status deployment/ui --timeout=180s
curl --fail --silent --show-error --retry 30 --retry-all-errors --retry-delay 2 --max-time 5 \
  -H 'Host: api.wishlist.localhost' http://127.0.0.1:8080/health >/dev/null
printf 'Wishlist ready after %ss\n' "$((SECONDS-started))"

#!/usr/bin/env bash
# Render tests for the litellm/ha-lb chart. Needs helm and python3 with PyYAML.
set -euo pipefail

chart="$(cd "$(dirname "$0")/.." && pwd)"
root="$(cd "$chart/../.." && pwd)"

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

helm lint "$chart" >/dev/null

# Off by default: nothing renders until an overlay sets the VIP.
helm template litellm "$chart" -n litellm >"$tmp/base.yaml"
python3 -c '
import sys, yaml
docs = [d for d in yaml.safe_load_all(open(sys.argv[1])) if d]
assert not docs, docs
' "$tmp/base.yaml"

cat >"$tmp/overlay.yaml" <<'YAML'
haLb:
  loadBalancerIP: 192.0.2.30
  sourceRanges:
  - 192.0.2.20/32
YAML

helm template litellm "$chart" -n litellm -f "$tmp/overlay.yaml" >"$tmp/on.yaml"
helm template litellm "$root/simple-service" -n litellm -f "$root/litellm/values.yaml" >"$tmp/app.yaml"
python3 - "$tmp/on.yaml" "$tmp/app.yaml" <<'PY'
import sys, yaml

load = lambda p: [d for d in yaml.safe_load_all(open(p)) if d]
(svc,) = load(sys.argv[1])
assert svc["kind"] == "Service"
assert svc["metadata"]["name"] == "litellm-ha"
assert svc["metadata"]["namespace"] == "litellm"
assert svc["metadata"]["annotations"] == {"lbipam.cilium.io/ips": "192.0.2.30"}

(dep,) = [d for d in load(sys.argv[2]) if d["kind"] == "Deployment"]
assert svc["spec"] == {
    "type": "LoadBalancer",
    "externalTrafficPolicy": "Cluster",
    "allocateLoadBalancerNodePorts": False,
    "loadBalancerSourceRanges": ["192.0.2.20/32"],
    "selector": dep["spec"]["selector"]["matchLabels"],
    "ports": [{"name": "http", "port": 4000, "targetPort": "http", "protocol": "TCP"}],
}, svc["spec"]
(c,) = dep["spec"]["template"]["spec"]["containers"]
assert [p["containerPort"] for p in c["ports"] if p["name"] == "http"] == [4000]
PY

out=$(helm template litellm "$chart" -f "$tmp/overlay.yaml" --set haLb.externalTrafficPolicy=Local)
case "$out" in
  *"externalTrafficPolicy: Local"*) ;;
  *) echo "FAIL: externalTrafficPolicy not taken from values" >&2; exit 1 ;;
esac

# rejects <message> <helm args...>
rejects() {
  local want="$1" out
  shift
  if out=$(helm template litellm "$chart" "$@" 2>&1); then
    echo "FAIL: accepted: $*" >&2
    exit 1
  fi
  case "$out" in
    *"$want"*) ;;
    *) echo "FAIL: $* failed for another reason: $out" >&2; exit 1 ;;
  esac
}

rejects "haLb.sourceRanges is required" --set haLb.loadBalancerIP=192.0.2.30
rejects "haLb.sourceRanges is required" -f "$tmp/overlay.yaml" --set-json 'haLb.sourceRanges=[]'
for bad in 'vip.example.com' '192.0.2' '192.0.2.256' '192.0.2.30/32' '2001:db8::1'; do
  rejects "haLb.loadBalancerIP must be an IPv4 address" -f "$tmp/overlay.yaml" \
    --set-string "haLb.loadBalancerIP=$bad"
done
# Single hosts only: anything wider than /32 is refused.
for bad in '' '192.0.2.20' '192.0.2.20/33' '192.0.2.256/32' '2001:db8::/64' \
  '0.0.0.0/0' '192.0.2.0/24' '192.0.2.20/31'; do
  rejects "haLb.sourceRanges entries must be IPv4 /32" -f "$tmp/overlay.yaml" \
    --set-string "haLb.sourceRanges[1]=$bad"
done

echo "PASS: litellm/ha-lb render"

#!/usr/bin/env bash
# Render tests for the argocd wrapper chart. Needs helm and python3 with PyYAML.
# Fetches the chart dependency (network) if charts/ does not have it.
set -euo pipefail

chart="$(cd "$(dirname "$0")/.." && pwd)"

compgen -G "$chart/charts/argo-cd-*.tgz" >/dev/null || helm dependency build "$chart" >/dev/null

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

helm show values "$chart"/charts/argo-cd-*.tgz >"$tmp/default.yaml"
helm template argocd "$chart" -n argocd >"$tmp/rendered.yaml"

python3 - "$tmp/default.yaml" "$tmp/rendered.yaml" <<'PY'
import sys, yaml

default = yaml.safe_load(open(sys.argv[1]))
docs = [d for d in yaml.safe_load_all(open(sys.argv[2])) if d]
(cm,) = [d for d in docs
         if d["kind"] == "ConfigMap" and d["metadata"]["name"] == "argocd-cm"]
data = cm["data"]

# Label tracking would let Argo prune controller-made EndpointSlices, which
# copy the labels of their Service.
method = data.get("application.resourceTrackingMethod", "annotation")
assert method in ("annotation", "annotation+label"), "tracking method: " + method

def pairs(text):
    return {(group, kind)
            for rule in yaml.safe_load(text)
            for group in rule["apiGroups"]
            for kind in rule["kinds"]}

got = pairs(data["resource.exclusions"])
assert not [p for p in got if p[1] == "EndpointSlice" and p[0] != "cilium.io"], \
    "EndpointSlice is still excluded"
for p in [("", "Endpoints"), ("coordination.k8s.io", "Lease"),
          ("cilium.io", "CiliumIdentity"), ("cilium.io", "CiliumEndpoint"),
          ("cilium.io", "CiliumEndpointSlice")]:
    assert p in got, "missing exclusion: %s" % (p,)

# Catches drift from the chart default when argo-cd is upgraded.
want = pairs(default["configs"]["cm"]["resource.exclusions"])
# The first default rule is a groups x kinds product. Dropping EndpointSlice and
# its group also drops two combinations that name no real resource.
want -= {("discovery.k8s.io", "EndpointSlice"), ("discovery.k8s.io", "Endpoints"),
         ("", "EndpointSlice")}
assert got == want, "out of sync with chart default: missing %s, extra %s" % (
    sorted(want - got), sorted(got - want))
PY

echo "PASS: argocd render"

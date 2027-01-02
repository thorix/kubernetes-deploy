#!/usr/bin/env bash
# Render tests for the remote-gpu chart. Needs helm and python3 with PyYAML.
set -euo pipefail

chart="$(cd "$(dirname "$0")/.." && pwd)"

helm lint "$chart" >/dev/null

helm template remote-gpu "$chart" -n remote-gpu | python3 -c '
import sys, yaml

docs = [d for d in yaml.safe_load_all(sys.stdin) if d]
svcs = {d["metadata"]["name"]: d for d in docs if d["kind"] == "Service"}
slices = [d for d in docs if d["kind"] == "EndpointSlice"]
assert len(docs) == 4, "unexpected object count: %d" % len(docs)
assert sorted(svcs) == ["ollama", "parakeet"], sorted(svcs)
assert len(slices) == 2, len(slices)

want = {"parakeet": (5092, 30592), "ollama": (11434, 31434)}
for name, (port, target) in want.items():
    spec = svcs[name]["spec"]
    assert "selector" not in spec, name + " has a selector"
    assert spec["ports"] == [{"name": "http", "port": port, "protocol": "TCP"}], spec["ports"]

    (s,) = [s for s in slices
            if s["metadata"]["labels"]["kubernetes.io/service-name"] == name]
    assert s["apiVersion"] == "discovery.k8s.io/v1"
    assert s["metadata"]["name"] == name + "-remote"
    assert s["metadata"]["labels"]["endpointslice.kubernetes.io/managed-by"] == "remote-gpu"
    assert s["addressType"] == "IPv4"
    assert s["endpoints"] == [{"addresses": ["192.0.2.10"]}], s["endpoints"]
    assert s["ports"] == [{"name": "http", "port": target, "protocol": "TCP"}], s["ports"]
'

# targetIP must be a non-empty dotted-quad IPv4 address.
for bad in '' 'gpu.example.com' '192.0.2' '192.0.2.256' '192.0.2.010' '2001:db8::1'; do
  if out=$(helm template remote-gpu "$chart" --set-string "targetIP=$bad" 2>&1); then
    echo "FAIL: targetIP '$bad' was accepted" >&2
    exit 1
  fi
  case "$out" in
    *"targetIP must be an IPv4 address"*) ;;
    *) echo "FAIL: targetIP '$bad' failed for another reason: $out" >&2; exit 1 ;;
  esac
done

echo "PASS: remote-gpu render"

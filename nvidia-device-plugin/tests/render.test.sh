#!/bin/bash
# Render checks for the nvidia-device-plugin wrapper chart.
# Run after: helm dependency build nvidia-device-plugin
set -euo pipefail

CHART="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
RENDERED="$(helm template ndp "$CHART" -n nvidia-device-plugin --include-crds)"

python3 -I -c '
import sys, yaml

docs = [d for d in yaml.safe_load_all(sys.stdin) if d]
failures = []

def check(ok, msg):
    if not ok:
        failures.append(msg)

def kind(k):
    return [d for d in docs if d["kind"] == k]

pcs = kind("PriorityClass")
check(len(pcs) == 1, "expected exactly one PriorityClass, got %d" % len(pcs))
for pc in pcs:
    check(pc["metadata"]["name"] == "dictation-critical", "PriorityClass name")
    check(pc.get("value") == 1000000, "PriorityClass value")
    check(pc.get("preemptionPolicy") == "PreemptLowerPriority", "preemptionPolicy")
    check(pc.get("globalDefault", False) is False, "globalDefault must be false")
    check(bool(pc.get("description")), "PriorityClass description")

plugin = [d for d in kind("DaemonSet")
          if any(c["name"] == "nvidia-device-plugin-ctr"
                 for c in d["spec"]["template"]["spec"]["containers"])]
check(len(plugin) == 1, "expected one device plugin DaemonSet, got %d" % len(plugin))
want = {"cpu": "50m", "memory": "64Mi"}
for ds in plugin:
    spec = ds["spec"]["template"]["spec"]
    check(spec.get("runtimeClassName") == "nvidia", "runtimeClassName")
    check(spec.get("nodeSelector") == {"nvidia.com/gpu.present": "true"}, "nodeSelector")
    for c in spec["containers"]:
        res = c.get("resources", {})
        check(res.get("requests") == want and res.get("limits") == want,
              "resources on %s" % c["name"])

# The MPS daemon has no off switch upstream; it must stay unschedulable.
for ds in kind("DaemonSet"):
    if ds not in plugin:
        sel = ds["spec"]["template"]["spec"].get("nodeSelector", {})
        check(sel.get("nvidia.com/mps.capable") == "true",
              "unexpected DaemonSet " + ds["metadata"]["name"])

check(not kind("ConfigMap"), "no ConfigMap (time-slicing or plugin config) expected")
check("timeSlicing" not in yaml.safe_dump_all(docs), "timeSlicing rendered")
check(not kind("Deployment") and not kind("CustomResourceDefinition"),
      "NFD or GFD components rendered")

for f in failures:
    print("FAIL: " + f)
if failures:
    sys.exit(1)
print("PASS: nvidia-device-plugin render")
' <<<"$RENDERED"

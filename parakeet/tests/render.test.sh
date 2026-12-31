#!/usr/bin/env bash
# Render checks for the parakeet app (simple-service with parakeet/values.yaml).
# Usage: bash parakeet/tests/render.test.sh
set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
RENDERED="$(helm template parakeet "$REPO/simple-service" -f "$REPO/parakeet/values.yaml" -n parakeet)"

python3 -I -c '
import sys, yaml

docs = [d for d in yaml.safe_load_all(sys.stdin) if d]
failures = []

def check(ok, msg):
    if not ok:
        failures.append(msg)

def of(k):
    return [d for d in docs if d["kind"] == k]

def one(k):
    found = of(k)
    check(len(found) == 1, "expected exactly one %s, got %d" % (k, len(found)))
    return found[0] if found else {}

for k in ("Policy", "KubernetesAuthEngineRole", "CiliumNetworkPolicy", "HTTPRoute"):
    check(not of(k), "unexpected " + k)

dep = one("Deployment")
spec = dep.get("spec", {}).get("template", {}).get("spec", {})
check(dep.get("spec", {}).get("replicas") == 1, "replicas")
check(dep.get("spec", {}).get("strategy") == {"type": "Recreate"}, "strategy Recreate")
check(spec.get("priorityClassName") == "dictation-critical", "priorityClassName")
check(spec.get("runtimeClassName") == "nvidia", "runtimeClassName")

containers = spec.get("containers", []) + spec.get("initContainers", [])
check(len(containers) == 1, "expected one container (no proxy sidecar)")
want = {"cpu": "2", "memory": "3Gi", "nvidia.com/gpu": 1}
for c in containers:
    res = c.get("resources", {})
    check(res.get("requests") == want and res.get("limits") == want,
          "requests == limits == %s on %s" % (want, c["name"]))
    repo, _, ref = c["image"].partition(":")
    check(repo == "ghcr.io/achetronic/parakeet"
          and ref.startswith("0.12.0-cuda@sha256:") and len(ref.split(":")[-1]) == 64,
          "image pinned by digest")
    env = {e["name"]: e for e in c.get("env", [])}
    check(env.get("PARAKEET_WORKERS", {}).get("value") == "1", "PARAKEET_WORKERS")
    check(env.get("PARAKEET_LOG_LEVEL", {}).get("value") in ("info", "warn"), "PARAKEET_LOG_LEVEL")
    # A Service named parakeet makes Kubernetes inject PARAKEET_PORT=tcp://...
    check(env.get("PARAKEET_PORT", {}).get("value") == "5092", "PARAKEET_PORT set explicitly")
    ref = env.get("PARAKEET_API_KEY", {}).get("valueFrom", {}).get("secretKeyRef", {})
    check(ref == {"name": "parakeet-api", "key": "PARAKEET_API_KEY"}, "API key from parakeet-api")
    check([p["containerPort"] for p in c.get("ports", [])] == [5092], "containerPort")
    for probe in ("startupProbe", "livenessProbe", "readinessProbe"):
        check(c.get(probe, {}).get("httpGet", {}).get("path") == "/health", probe + " on /health")

svc = one("Service").get("spec", {})
check(svc.get("type") == "NodePort", "Service type")
check(svc.get("externalTrafficPolicy") == "Local", "externalTrafficPolicy")
ports = svc.get("ports", [])
check(len(ports) == 1 and ports[0].get("port") == 5092 and ports[0].get("targetPort") == 5092
      and ports[0].get("nodePort") == 30592, "Service port 5092, nodePort 30592")

np = one("NetworkPolicy").get("spec", {})
check(np.get("policyTypes") == ["Ingress"] and np.get("ingress") == [], "base policy denies all ingress")
labels = dep.get("spec", {}).get("template", {}).get("metadata", {}).get("labels", {})
selector = np.get("podSelector", {}).get("matchLabels", {})
check(bool(selector) and selector.items() <= labels.items(), "NetworkPolicy selects the pod")

crb = one("ClusterRoleBinding")
check(crb.get("roleRef", {}).get("name") == "system:auth-delegator", "auth-delegator role")
sa = one("ServiceAccount").get("metadata", {}).get("name")
check(crb.get("subjects") == [{"kind": "ServiceAccount", "name": sa, "namespace": "parakeet"}],
      "auth-delegator binds the dedicated service account")
check(spec.get("serviceAccountName") == sa == "parakeet", "serviceAccountName")

auth = one("VaultAuth").get("spec", {}).get("kubernetes", {})
check(auth.get("serviceAccount") == "parakeet" and auth.get("role") == "parakeet", "VaultAuth role and SA")
vss = one("VaultStaticSecret").get("spec", {})
check(vss.get("path") == "parakeet/api"
      and vss.get("destination", {}).get("name") == "parakeet-api", "parakeet/api -> parakeet-api")

for f in failures:
    print("FAIL: " + f)
if failures:
    sys.exit(1)
print("PASS: parakeet render")
' <<<"$RENDERED"

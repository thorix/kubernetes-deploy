#!/usr/bin/env bash
# Render checks for the ollama-nvidia app (simple-service with
# ollama-nvidia/values.yaml).
# Usage: bash ollama-nvidia/tests/render.test.sh
set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
RENDERED="$(helm template ollama-nvidia "$REPO/simple-service" -f "$REPO/ollama-nvidia/values.yaml" -n ollama-nvidia)"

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
check(not spec.get("hostNetwork"), "no hostNetwork")

inits = spec.get("initContainers", [])
conts = spec.get("containers", [])
check(len(inits) == 1, "one init container")
check([c["name"] for c in conts] == ["ollama-nvidia", "proxy"], "containers: ollama-nvidia, proxy")
init = inits[0] if inits else {}
main = next((c for c in conts if c["name"] == "ollama-nvidia"), {})
proxy = next((c for c in conts if c["name"] == "proxy"), {})

# Guaranteed QoS on all three, no GPU resource request
for c, cpu, mem in ((init, "4", "3Gi"), (main, "4", "3Gi"), (proxy, "100m", "64Mi")):
    want = {"cpu": cpu, "memory": mem}
    res = c.get("resources", {})
    check(res.get("requests") == want and res.get("limits") == want,
          "requests == limits == %s on %s" % (want, c.get("name")))

ollama = "ollama/ollama:0.40.26@sha256:668c3d617fb5909328accbb74eb435e2fde5573a6b8227636c6d90fa0abf52b5"
nginx = "nginxinc/nginx-unprivileged:1.31.7-alpine@sha256:b5047b9b76845eac124358373c6852377c52e4b05834a47647e955dd91cb8f1e"
check(main.get("image") == ollama and init.get("image") == ollama, "ollama image pinned")
check(proxy.get("image") == nginx, "nginx image pinned")

def env(c):
    return {e["name"]: e for e in c.get("env", [])}

want_env = {
    "OLLAMA_HOST": "127.0.0.1:11434",
    "OLLAMA_KEEP_ALIVE": "-1",
    "OLLAMA_MAX_LOADED_MODELS": "1",
    "OLLAMA_NUM_PARALLEL": "1",
    "OLLAMA_CONTEXT_LENGTH": "4096",
    "OLLAMA_FLASH_ATTENTION": "1",
    "OLLAMA_KV_CACHE_TYPE": "q8_0",
    "NVIDIA_VISIBLE_DEVICES": "all",
}
got = {n: e.get("value") for n, e in env(main).items()}
check(got == want_env, "main env: %s" % got)
check(env(init).get("OLLAMA_HOST", {}).get("value") == "127.0.0.1:11434", "init binds loopback")
for c in (init, main):
    check("OLLAMA_DEBUG" not in env(c), "OLLAMA_DEBUG unset on %s" % c.get("name"))
    check("envFrom" not in c, "no envFrom on %s" % c.get("name"))

ref = env(init).get("MODELS", {}).get("valueFrom", {}).get("configMapKeyRef")
check(ref == {"name": "ollama-nvidia-models", "key": "MODELS"}, "init MODELS from ConfigMap")
cms = {d["metadata"]["name"]: d.get("data", {}) for d in of("ConfigMap")}
check(cms.get("ollama-nvidia-models") == {"MODELS": "gemma4:12b-it-qat"}, "base MODELS")
script = " ".join(init.get("command", []) + init.get("args", []))
for part in ("ollama serve", "until ollama list", "for m in $MODELS", "ollama pull"):
    check(part in script, "init script has " + part)
check("[ \"$tries\" -lt 120 ] ||" in script and "tries=$((tries + 1))" in script and "exit 1" in script,
      "init wait loop is bounded")

# models volume on both ollama containers
for c in (init, main):
    mounts = {m["mountPath"]: m["name"] for m in c.get("volumeMounts", [])}
    check(mounts.get("/root/.ollama") == "data", "models volume on %s" % c.get("name"))
pvc = one("PersistentVolumeClaim")
check(pvc.get("spec", {}).get("storageClassName") == "local-path"
      and pvc.get("spec", {}).get("resources", {}).get("requests", {}).get("storage") == "40Gi"
      and pvc.get("spec", {}).get("accessModes") == ["ReadWriteOnce"], "40Gi local-path PVC")
vols = {v["name"]: v for v in spec.get("volumes", [])}
check(vols.get("data", {}).get("persistentVolumeClaim", {}).get("claimName")
      == pvc.get("metadata", {}).get("name"), "data volume uses the PVC")

# proxy wiring
ref = env(proxy).get("OLLAMA_PROXY_KEY", {}).get("valueFrom", {}).get("secretKeyRef")
check(ref == {"name": "ollama-nvidia-proxy", "key": "OLLAMA_PROXY_KEY"}, "proxy key from Secret")
check(env(proxy).get("NGINX_ENVSUBST_FILTER", {}).get("value") == "^OLLAMA_PROXY_KEY$",
      "envsubst limited to the key")
for c in (init, main):
    check("OLLAMA_PROXY_KEY" not in env(c), "key only on the proxy")
mounts = {m["mountPath"]: m["name"] for m in proxy.get("volumeMounts", [])}
check(mounts.get("/etc/nginx/templates") == "config", "template mounted")
check("emptyDir" in vols.get(mounts.get("/etc/nginx/conf.d"), {}), "conf.d is an emptyDir")
check(vols.get("config", {}).get("configMap", {}).get("name") == "ollama-nvidia", "config volume")
tpl = cms.get("ollama-nvidia", {}).get("default.conf.template", "")
directives = [l.strip() for l in tpl.splitlines() if l.strip() and not l.strip().startswith("#")]
for part in ("listen 11435", "access_log off;", "location / {", "location = /api/chat ",
             "location = /api/show ", "location = /api/tags ", "location = /v1/chat/completions "):
    check(any(part in l for l in directives), "template has " + part)
check(not any("debug" in l for l in directives), "no debug logging")
check(sum(l.startswith("location") for l in directives) == 5, "no other locations")

# the sidecar refuses to start without a key: an executable entrypoint script
guard = "05-require-key.sh"
check(any(m.get("name") == "config" and m.get("subPath") == guard
          and m.get("mountPath") == "/docker-entrypoint.d/" + guard
          for m in proxy.get("volumeMounts", [])), "key guard mounted into /docker-entrypoint.d")
check(vols.get("config", {}).get("configMap", {}).get("defaultMode") == 0o555, "key guard is executable")
check("-lt 32" in cms.get("ollama-nvidia", {}).get(guard, ""), "key guard requires 32 characters")
check("command" not in proxy and "args" not in proxy, "image entrypoint runs the guard")

# only the proxy port is reachable from outside the pod
check([p["containerPort"] for p in proxy.get("ports", [])] == [11435], "proxy containerPort")
for c in conts + inits:
    check(not any("hostPort" in p for p in c.get("ports", [])), "no hostPort")
svc = one("Service").get("spec", {})
check(svc.get("type") == "NodePort", "Service type")
check(svc.get("externalTrafficPolicy") == "Local", "externalTrafficPolicy")
check(svc.get("ports") == [{"name": "proxy", "port": 11434, "targetPort": 11435,
                            "nodePort": 31434, "protocol": "TCP"}],
      "Service 11434 -> 11435, nodePort 31434")

np = one("NetworkPolicy").get("spec", {})
check(np.get("policyTypes") == ["Ingress"] and np.get("ingress") == [], "base policy denies all ingress")
labels = dep.get("spec", {}).get("template", {}).get("metadata", {}).get("labels", {})
selector = np.get("podSelector", {}).get("matchLabels", {})
check(bool(selector) and selector.items() <= labels.items(), "NetworkPolicy selects the pod")

crb = one("ClusterRoleBinding")
check(crb.get("roleRef", {}).get("name") == "system:auth-delegator", "auth-delegator role")
sa = one("ServiceAccount").get("metadata", {}).get("name")
check(crb.get("subjects") == [{"kind": "ServiceAccount", "name": sa, "namespace": "ollama-nvidia"}],
      "auth-delegator binds the dedicated service account")
check(spec.get("serviceAccountName") == sa == "ollama-nvidia", "serviceAccountName")
check(spec.get("automountServiceAccountToken") is False, "no SA token in the pod")

auth = one("VaultAuth").get("spec", {}).get("kubernetes", {})
check(auth.get("serviceAccount") == "ollama-nvidia" and auth.get("role") == "ollama-nvidia",
      "VaultAuth role and SA")
vss = one("VaultStaticSecret").get("spec", {})
check(vss.get("path") == "ollama-nvidia/proxy"
      and vss.get("destination", {}).get("name") == "ollama-nvidia-proxy",
      "ollama-nvidia/proxy -> ollama-nvidia-proxy")

for f in failures:
    print("FAIL: " + f)
if failures:
    sys.exit(1)
print("PASS: ollama-nvidia render")
' <<<"$RENDERED"

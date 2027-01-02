#!/usr/bin/env bash
# Render tests for the litellm app: simple-service chart + litellm/values.yaml,
# and the tailnet Ingress. ha-lb has its own tests.
# Needs helm and python3 with PyYAML.
set -euo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"

helm template litellm "$root/simple-service" -n litellm -f "$root/litellm/values.yaml" | python3 -c '
import sys, yaml

docs = [d for d in yaml.safe_load_all(sys.stdin) if d]
(cm,) = [d for d in docs if d["kind"] == "ConfigMap" and "config.yaml" in d.get("data", {})]
cfg = yaml.safe_load(cm["data"]["config.yaml"])

models = {m["model_name"]: m for m in cfg["model_list"]}
assert len(models) == len(cfg["model_list"]), "duplicate model_name"

ollama = "http://ollama.remote-gpu.svc.cluster.local:11434"
assert models["stt"] == {
    "model_name": "stt",
    "litellm_params": {
        "model": "openai/parakeet-tdt-0.6b-v3",
        "api_base": "http://parakeet.remote-gpu.svc.cluster.local:5092/v1",
        "api_key": "os.environ/PARAKEET_API_KEY",
    },
    "model_info": {"mode": "audio_transcription"},
}, models.get("stt")
for name, model in (("dictation-cleanup", "ollama_chat/gemma4:12b-it-qat"),
                    ("dictation-cleanup-b", "ollama_chat/qwen3.5:9b")):
    assert models[name]["litellm_params"] == {
        "model": model,
        "api_base": ollama,
        "api_key": "os.environ/OLLAMA_PROXY_KEY",
        "temperature": 0,
        "reasoning_effort": "none",
    }, models[name]

assert cfg["litellm_settings"]["turn_off_message_logging"] is True
assert cfg["litellm_settings"]["callbacks"] == ["prometheus", "otel"]
assert cfg["general_settings"]["store_prompts_in_spend_logs"] is False

(cnp,) = [d for d in docs if d["kind"] == "CiliumNetworkPolicy"]
spec = cnp["spec"]

def ports(rule):
    return sorted((p["port"], p["protocol"]) for t in rule.get("toPorts", []) for p in t["ports"])

(api,) = [r for r in spec["ingress"] if ("4000", "TCP") in ports(r)]
namespaces = [e["matchLabels"].get("k8s:io.kubernetes.pod.namespace") for e in api["fromEndpoints"]]
assert "tailscale" in namespaces, namespaces

(svc,) = [r for r in spec["egress"] if "toServices" in r]
assert sorted((s["k8sService"]["namespace"], s["k8sService"]["serviceName"]) for s in svc["toServices"]) == [
    ("remote-gpu", "ollama"), ("remote-gpu", "parakeet")], svc["toServices"]
assert ports(svc) == [("30592", "TCP"), ("31434", "TCP")], ports(svc)
assert not [r for r in spec["egress"] if "toCIDR" in r or "toCIDRSet" in r], "no CIDR egress in the base"
'

# Tailnet Ingress: dedicated tag, backed by the Service the app renders.
helm template litellm "$root/litellm/tailnet" -n litellm | python3 -c '
import sys, yaml

(ing,) = [d for d in yaml.safe_load_all(sys.stdin) if d]
assert ing["kind"] == "Ingress"
assert ing["metadata"]["name"] == "litellm-tailnet"
assert ing["metadata"]["annotations"] == {"tailscale.com/tags": "tag:k8s-litellm"}
assert ing["spec"] == {
    "ingressClassName": "tailscale",
    "defaultBackend": {"service": {"name": "litellm", "port": {"number": 4000}}},
    "tls": [{"hosts": ["litellm"]}],
}, ing["spec"]
'

# Gateway route: none without a hostname; with one, exactly the two API paths.
helm template litellm "$root/simple-service" -n litellm -f "$root/litellm/values.yaml" |
  grep -q '^kind: HTTPRoute' && { echo "FAIL: HTTPRoute without a hostname" >&2; exit 1; }
helm template litellm "$root/simple-service" -n litellm -f "$root/litellm/values.yaml" \
  --set httproute.hostname=litellm.example.test | python3 -c '
import sys, yaml

(route,) = [d for d in yaml.safe_load_all(sys.stdin) if d and d["kind"] == "HTTPRoute"]
(rule,) = route["spec"]["rules"]
assert rule["matches"] == [{"path": {"type": "Exact", "value": p}}
                           for p in ("/v1/audio/transcriptions", "/v1/chat/completions")], rule["matches"]
assert rule["backendRefs"] == [{"name": "litellm", "port": 4000}], rule["backendRefs"]
'

# The private overlay is shared with ha-lb: simple-service must ignore haLb.
base="$(helm template litellm "$root/simple-service" -n litellm -f "$root/litellm/values.yaml")"
shared="$(helm template litellm "$root/simple-service" -n litellm -f "$root/litellm/values.yaml" \
  --set haLb.loadBalancerIP=192.0.2.30 --set 'haLb.sourceRanges={192.0.2.20/32}')"
[ "$base" = "$shared" ] || { echo "FAIL: haLb changes the simple-service render" >&2; exit 1; }

echo "PASS: litellm render"

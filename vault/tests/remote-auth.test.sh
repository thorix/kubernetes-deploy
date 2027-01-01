#!/usr/bin/env bash
# Render tests for templates/remote-kubernetes-auth.yaml.
# Usage: vault/tests/remote-auth.test.sh   (needs helm, python3 with PyYAML)
set -euo pipefail

chart_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

# Render a temp copy without the upstream subchart: the templates under test do
# not use it, so the test needs no network and leaves the chart untouched.
cp -r "$chart_dir/templates" "$chart_dir/values.yaml" "$tmp/"
sed '/^dependencies:/,$d' "$chart_dir/Chart.yaml" > "$tmp/Chart.yaml"

# Obviously fake PEM; only its multi-line shape matters.
cat > "$tmp/fixture.yaml" <<'YAML'
remoteKubernetesAuth:
  enabled: true
  mount:
    path: chaos
    name: kubernetes
  kubernetesHost: https://chaos.lan:6443
  kubernetesCACert: |
    -----BEGIN CERTIFICATE-----
    RkFLRS1MSU5FLU9ORS1OT1QtQS1SRUFMLUNFUlRJRklDQVRF
    RkFLRS1MSU5FLVRXTy1OT1QtQS1SRUFMLUNFUlRJRklDQVRF
    -----END CERTIFICATE-----
  roles:
    - name: chaos-parakeet
      namespace: parakeet
      serviceAccount: parakeet
      secrets: [parakeet/api]
YAML

render() { helm template vault "$tmp" -n vault "$@"; }

render > "$tmp/default.yaml"
render -f "$tmp/fixture.yaml" > "$tmp/enabled.yaml"

python3 - "$tmp" <<'PY'
import sys
import yaml

tmp = sys.argv[1]


def load(name):
    with open(f"{tmp}/{name}") as fh:
        return [d for d in yaml.safe_load_all(fh) if d]


def key(doc):
    return (doc["kind"], doc["metadata"]["name"])


def check(cond, msg):
    if not cond:
        sys.exit(f"FAIL: {msg}")


default, enabled, fixture = load("default.yaml"), load("enabled.yaml"), load("fixture.yaml")[0]
default_keys = [key(d) for d in default]

for kind in ("AuthEngineMount", "Policy", "KubernetesAuthEngineRole"):
    check(all(k != kind for k, _ in default_keys), f"default render has a {kind}")
check([k for k in default_keys if k[0] == "KubernetesAuthEngineConfig"]
      == [("KubernetesAuthEngineConfig", "kubernetes")],
      "default render must keep only the in-cluster auth config")

keys = [key(d) for d in enabled]
check(len(keys) == len(set(keys)), f"duplicate kind/name: {keys}")
added = [d for d in enabled if key(d) not in default_keys]
check(sorted(d["kind"] for d in added) == [
    "AuthEngineMount", "KubernetesAuthEngineConfig", "KubernetesAuthEngineRole", "Policy",
], f"unexpected added resources: {[key(d) for d in added]}")
check([d for d in enabled if key(d) in default_keys] == default, "existing resources changed")

spec = {d["kind"]: d["spec"] for d in added}
for kind, s in spec.items():
    check(s["connection"] == {"address": "http://vault.vault.svc.cluster.local:8200",
                              "tLSConfig": {"skipVerify": True}}, f"{kind} connection")
    check(s["authentication"] == {"path": "kubernetes", "role": "vault-config-operator",
                                  "serviceAccount": {"name": "default"}}, f"{kind} authentication")

mount = spec["AuthEngineMount"]
check((mount["path"], mount["name"], mount["type"]) == ("chaos", "kubernetes", "kubernetes"), "mount")

# The operator writes the config to auth/<spec.path>/<spec.name>/config.
config = spec["KubernetesAuthEngineConfig"]
check((config["path"], config["name"]) == ("chaos", "kubernetes"), "config path/name")
check(config["kubernetesHost"] == "https://chaos.lan:6443", "config host")
check(config["kubernetesCACert"] == fixture["remoteKubernetesAuth"]["kubernetesCACert"],
      f"CA cert not preserved: {config['kubernetesCACert']!r}")
check(config["disableLocalCAJWT"] is True, "disableLocalCAJWT")
# The operator always sends this field; true matches Vault's default.
check(config["disableISSValidation"] is True, "disableISSValidation")
check("tokenReviewerServiceAccount" not in config, "tokenReviewerServiceAccount must be unset")

policy = spec["Policy"]
check((policy["name"], policy["type"]) == ("chaos-parakeet", "acl"), "policy name/type")
check(policy["policy"].split() == """
path "kv/data/parakeet/api" { capabilities = ["read"] }
path "kv/metadata/parakeet/api" { capabilities = ["read", "list"] }
""".split(), f"policy HCL:\n{policy['policy']}")

# The operator writes the role to auth/<spec.path>/role/<spec.name>.
role = spec["KubernetesAuthEngineRole"]
check((role["path"], role["name"]) == ("chaos/kubernetes", "chaos-parakeet"), "role path/name")
check(role["targetServiceAccounts"] == ["parakeet"], "role service account")
check(role["targetNamespaces"] == {"targetNamespaces": ["parakeet"]}, "role namespace")
check(role["audience"] == "vault", "role audience")
check(role["policies"] == ["chaos-parakeet"], "role policies")
check((role.get("tokenTTL"), role.get("tokenMaxTTL")) == (3600, 86400),
      f"default token TTLs: {role.get('tokenTTL')!r} {role.get('tokenMaxTTL')!r}")
PY

# Each required value must fail the render with its own message.
expect_required() {
  local set_arg="$1" message="$2"
  if render -f "$tmp/fixture.yaml" --set-json "$set_arg" >/dev/null 2>"$tmp/err"; then
    echo "FAIL: render succeeded with $set_arg" >&2
    exit 1
  fi
  grep -qF "$message" "$tmp/err" || { echo "FAIL: expected '$message', got:" >&2; cat "$tmp/err" >&2; exit 1; }
}

prefix=remoteKubernetesAuth
expect_required "$prefix.kubernetesHost=\"\"" "$prefix.kubernetesHost is required"
expect_required "$prefix.kubernetesCACert=\"\"" "$prefix.kubernetesCACert is required"
expect_required "$prefix.mount.path=\"\"" "$prefix.mount.path is required"
expect_required "$prefix.mount.name=\"\"" "$prefix.mount.name is required"
expect_required "$prefix.roles=[{\"name\":\"r\",\"namespace\":\"n\",\"serviceAccount\":\"s\",\"secrets\":[]}]" \
  "$prefix.roles[].secrets is required"

# Role TTLs are overridable and stay integers.
render -f "$tmp/fixture.yaml" --set-json \
  "$prefix.roles=[{\"name\":\"r\",\"namespace\":\"n\",\"serviceAccount\":\"s\",\"secrets\":[\"a/b\"],\"tokenTTL\":600,\"tokenMaxTTL\":1200}]" \
  > "$tmp/ttl.yaml"
grep -qx '  tokenTTL: 600' "$tmp/ttl.yaml" && grep -qx '  tokenMaxTTL: 1200' "$tmp/ttl.yaml" \
  || { echo "FAIL: token TTL override" >&2; exit 1; }

# Wildcards would widen the policy grant.
for secret in 'a/*' '*' 'a/+/b' 'a*'; do
  expect_required "$prefix.roles=[{\"name\":\"r\",\"namespace\":\"n\",\"serviceAccount\":\"s\",\"secrets\":[\"ok/path\",\"$secret\"]}]" \
    "$prefix.roles[].secrets must not contain * or +"
done

echo "PASS: remote-auth"

#!/usr/bin/env bash
# Render tests for the opt-in gates of simple-service.
# Usage: bash simple-service/tests/gates.test.sh
set -uo pipefail

TESTS="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CHART="$(dirname "$TESTS")"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
failures=0

# render <args...>: helm template as release "app" in namespace "apps"
render() { helm template app "$CHART" -n apps "$@"; }

# check <name> <python assertion> <helm args...>
# The assertion sees `docs` (all manifests) and `of(kind)`.
check() {
  local name="$1" code="$2"
  shift 2
  if render "$@" >"$TMP/out.yaml" 2>"$TMP/err" &&
    python3 -I -c '
import sys, yaml
docs = [d for d in yaml.safe_load_all(open(sys.argv[1])) if d]
def of(kind): return [d for d in docs if d["kind"] == kind]
exec(sys.argv[2])
' "$TMP/out.yaml" "$code" 2>>"$TMP/err"; then
    echo "ok   $name"
  else
    echo "FAIL $name"
    tail -n 3 "$TMP/err" | sed 's/^/     /'
    failures=$((failures + 1))
  fi
}

v() { echo "$TESTS/values/$1.yaml"; }

check manageVault_false_skips_policy_and_role '
assert not of("Policy") and not of("KubernetesAuthEngineRole")
for k in ("VaultConnection", "VaultAuth", "VaultStaticSecret"):
    assert len(of(k)) == 1, k
' -f "$(v vault)" -f "$(v manage-vault-false)"

check manageVault_default_renders_policy '
assert len(of("Policy")) == 1 and len(of("KubernetesAuthEngineRole")) == 1
' -f "$(v vault)"

check vaultauth_uses_custom_mount '
assert of("VaultAuth")[0]["spec"]["mount"] == "chaos/kubernetes"
' -f "$(v vault)" -f "$(v custom-mount)"

check auth_delegator_binding '
[b] = of("ClusterRoleBinding")
assert b["metadata"]["name"] == "apps-app-simple-service-auth-delegator"
assert b["roleRef"] == {"apiGroup": "rbac.authorization.k8s.io", "kind": "ClusterRole", "name": "system:auth-delegator"}
[sa] = of("ServiceAccount")
assert b["subjects"] == [{"kind": "ServiceAccount", "name": sa["metadata"]["name"], "namespace": "apps"}]
' -f "$(v vault)" -f "$(v auth-delegator)"

check auth_delegator_needs_vault '
assert not of("ClusterRoleBinding")
' -f "$(v auth-delegator)"

check k8s_netpol_ipblock '
[p] = of("NetworkPolicy")
assert p["apiVersion"] == "networking.k8s.io/v1"
assert p["spec"]["policyTypes"] == ["Ingress"]
assert p["spec"]["podSelector"]["matchLabels"] == {"app.kubernetes.io/name": "simple-service", "app.kubernetes.io/instance": "app"}
[r] = p["spec"]["ingress"]
assert r["from"][0]["ipBlock"]["cidr"] == "192.0.2.10/32" and r["ports"][0]["port"] == 5092
' -f "$(v k8s-netpol)"

check k8s_netpol_empty_ingress_denies '
assert of("NetworkPolicy")[0]["spec"]["ingress"] == []
' --set k8sNetworkPolicy.enabled=true

check nodeport_etp_local '
s = of("Service")[0]["spec"]
assert s["externalTrafficPolicy"] == "Local" and s["ports"][0]["nodePort"] == 30592
' -f "$(v nodeport-etp)"

check etp_ignored_on_clusterip '
assert "externalTrafficPolicy" not in of("Service")[0]["spec"]
' -f "$(v nodeport-etp)" --set service.type=ClusterIP

check etp_load_balancer '
assert of("Service")[0]["spec"]["externalTrafficPolicy"] == "Local"
' -f "$(v nodeport-etp)" --set service.type=LoadBalancer

check lb_source_ranges '
assert of("Service")[0]["spec"]["loadBalancerSourceRanges"] == ["192.0.2.20/32"]
' -f "$(v lb-source-ranges)"

check lb_source_ranges_ignored_for_clusterip '
assert "loadBalancerSourceRanges" not in of("Service")[0]["spec"]
' -f "$(v lb-source-ranges)" --set service.type=ClusterIP

check priority_class_deployment '
assert of("Deployment")[0]["spec"]["template"]["spec"]["priorityClassName"] == "dictation-critical"
' -f "$(v priority-class)"

check priority_class_statefulset '
assert of("StatefulSet")[0]["spec"]["template"]["spec"]["priorityClassName"] == "dictation-critical"
' -f "$(v priority-class)" --set workloadType=StatefulSet

check defaults_render_no_new_fields '
assert not of("NetworkPolicy") and not of("ClusterRoleBinding")
assert "priorityClassName" not in of("Deployment")[0]["spec"]["template"]["spec"]
s = of("Service")[0]["spec"]
assert "externalTrafficPolicy" not in s and "loadBalancerSourceRanges" not in s
'

check cnp_extra_rules_append '
s = of("CiliumNetworkPolicy")[0]["spec"]
assert [r["fromCIDR"][0] for r in s["ingress"]] == ["192.0.2.1/32", "198.51.100.1/32"]
assert [r["toCIDR"][0] for r in s["egress"]] == ["192.0.2.2/32", "198.51.100.2/32"]
' -f "$(v cnp-extra-rules)"

check cnp_extra_rules_alone_under_deny_all '
s = of("CiliumNetworkPolicy")[0]["spec"]
assert s["egress"] == [{"toCIDR": ["198.51.100.2/32"]}]
' -f "$(v cnp-extra-only-deny)"

check replica_zero_renders_zero '
assert of("Deployment")[0]["spec"]["replicas"] == 0
' --set replicaCount=0

check replica_zero_renders_zero_statefulset '
assert of("StatefulSet")[0]["spec"]["replicas"] == 0
' --set replicaCount=0 --set workloadType=StatefulSet

check replica_unset_renders_one '
assert of("Deployment")[0]["spec"]["replicas"] == 1
' --set replicaCount=null

check replica_unset_renders_one_statefulset '
assert of("StatefulSet")[0]["spec"]["replicas"] == 1
' --set replicaCount=null --set workloadType=StatefulSet

check httproute_default_single_prefix_match '
[r] = of("HTTPRoute")
[rule] = r["spec"]["rules"]
assert rule["matches"] == [{"path": {"type": "PathPrefix", "value": "/"}}]
' --set httproute.enabled=true --set httproute.hostname=app.example.test

check httproute_empty_paths_is_default '
assert of("HTTPRoute")[0]["spec"]["rules"][0]["matches"] == [{"path": {"type": "PathPrefix", "value": "/"}}]
' --set httproute.enabled=true --set httproute.hostname=app.example.test --set-json 'httproute.paths=[]' --set httproute.pathType=Exact

check httproute_paths_render_one_match_each '
[rule] = of("HTTPRoute")[0]["spec"]["rules"]
assert rule["matches"] == [{"path": {"type": "PathPrefix", "value": p}} for p in ("/a", "/b/c")]
[backend] = rule["backendRefs"]
assert backend == {"name": "app-simple-service", "port": 80}
' --set httproute.enabled=true --set httproute.hostname=app.example.test --set 'httproute.paths={/a,/b/c}'

check httproute_paths_exact '
[rule] = of("HTTPRoute")[0]["spec"]["rules"]
assert rule["matches"] == [{"path": {"type": "Exact", "value": p}} for p in ("/a", "/b/c")]
' --set httproute.enabled=true --set httproute.hostname=app.example.test --set 'httproute.paths={/a,/b/c}' --set httproute.pathType=Exact

# gatewayOnly adds its rules beside the custom ones, it does not replace them.
check cnp_gateway_only_keeps_custom_rules '
r = of("CiliumNetworkPolicy")[0]["spec"]["ingress"]
assert "ingress" in r[0]["fromEntities"]
assert [x["fromCIDR"][0] for x in r if "fromCIDR" in x] == ["192.0.2.1/32", "198.51.100.1/32"]
' -f "$(v cnp-extra-rules)" --set networkPolicy.ingress.gatewayOnly=true

# A chart version bump must not roll pods: checksum annotations stay put.
checksums() {
  helm template app "$1" -n apps -f "$(v configmaps)" | grep 'checksum/'
}
cp -r "$CHART" "$TMP/bumped"
sed -i 's/^version: .*/version: 99.0.0/' "$TMP/bumped/Chart.yaml"
now="$(checksums "$CHART")"
if [[ "$(grep -c . <<<"$now")" -eq 2 && "$now" == "$(checksums "$TMP/bumped")" ]]; then
  echo "ok   version_bump_keeps_config_checksums"
else
  echo "FAIL version_bump_keeps_config_checksums"
  failures=$((failures + 1))
fi

# Test fixtures must not ship in the published chart.
if helm package "$CHART" -d "$TMP/pkg" >/dev/null 2>&1 &&
  ! tar -tzf "$TMP"/pkg/*.tgz | grep -q '/tests/'; then
  echo "ok   package_excludes_tests"
else
  echo "FAIL package_excludes_tests"
  failures=$((failures + 1))
fi

echo "$failures failure(s)"
[[ $failures -eq 0 ]]

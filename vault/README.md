

# Create Vault policy for reading tunnel credentials
vault policy write cloudflare-tunnel-ro - <<EOF
path "kv/data/cloudflare/tunnel-credentials" {
capabilities = ["read"]
}
EOF

# Create Kubernetes auth role (binds to external-secrets-operator service account)
vault write auth/kubernetes/role/cloudflare-tunnel \
    bound_service_account_names=external-secrets-operator \
    bound_service_account_namespaces=cloudflare-tunnel \
    policies=cloudflare-tunnel-ro \
    ttl=24h

## Remote Kubernetes auth (`remoteKubernetesAuth`)

Lets workloads in a second cluster log in to this Vault with their own
ServiceAccount JWTs. Off by default; enable it from the environment overlay.
Field reference: `values.yaml`.

```yaml
remoteKubernetesAuth:
  enabled: true
  mount: {path: <path>, name: <name>}   # auth/<path>/<name>
  kubernetesHost: https://<remote api>:6443
  kubernetesCACert: |
    -----BEGIN CERTIFICATE-----
    ...
    -----END CERTIFICATE-----
  roles:
    - name: <role>
      namespace: <namespace>
      serviceAccount: <service account>
      secrets: [<app>/<secret>]
```

Requirements in the remote cluster:

- No reviewer token is stored in Vault. Each client ServiceAccount reviews its
  own token, so bind it to the `system:auth-delegator` ClusterRole.
- Clients log in at mount `<path>/<name>` with a token whose audience is `vault`.

Secret paths must name exact secrets (`*` and `+` are rejected). Vault tokens
default to `tokenTTL: 3600` and `tokenMaxTTL: 86400` seconds per role.

The vault-config-operator Vault policy must also allow:

```hcl
path "sys/auth" {
  capabilities = ["read"]
}
path "sys/auth/<path>/<name>" {
  capabilities = ["create", "read", "update", "delete", "sudo"]
}
path "sys/auth/<path>/<name>/tune" {
  capabilities = ["read", "update", "sudo"]
}
path "auth/<path>/<name>/config" {
  capabilities = ["create", "read", "update", "delete"]
}
path "auth/<path>/<name>/role/*" {
  capabilities = ["create", "read", "update", "delete", "list"]
}
# One per role (already covered if the operator holds sys/policies/acl/*).
path "sys/policies/acl/<role>" {
  capabilities = ["create", "read", "update", "delete"]
}
```


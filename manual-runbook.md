# External Argo CD → OpenShift (namespace-scoped): manual runbook

Last updated: 2026-12-10

This runbook does every step by hand, so each command can be read before it runs. The same steps run in one
command with `make-argocd-kubeconfig.sh`; see [README.md](README.md).

## Summary

The external open-source Argo CD manages this OpenShift cluster as a plain Kubernetes cluster. It connects with a bearer token for one ServiceAccount and has admin rights only in the namespaces we list.

| Decision | Choice | Why |
| --- | --- | --- |
| Identity | ServiceAccount `<team>-argocd-manager` in `kube-system` | One identity, outside every app namespace; added per namespace by RoleBinding |
| Permissions | ClusterRole `admin` bound by a RoleBinding in each target namespace | Namespace admin only: no cluster-admin, no ClusterRoleBinding |
| Token | Manually created Secret of type `kubernetes.io/service-account-token` | No expiry; revoked by deleting the Secret |
| TLS | Corporate root CA (+ intermediates) as `caData`; `insecure: true` only as fallback | The API serves a custom certificate signed by our CA |
| Argo CD registration | Declarative cluster Secret with `namespaces` set and `clusterResources: "false"` | Argo CD only watches and syncs the listed namespaces |
| Argo CD watch behaviour | `resource.respectRBAC: normal` in `argocd-cm` | Argo CD skips resource types the token cannot list, instead of failing the cluster sync |

Follow **Procedure** below: every file is created inline with `cat <<EOF`. Steps 1–7 also run in one go with `./make-argocd-kubeconfig.sh -t <team> -n ns1,ns2 -d <argocd-namespace>` (see [README.md](README.md)).

## How it works

<!-- markdownlint-disable MD033 -->
<img src="docs/diagrams/runbook-architecture/architecture.light.png" alt="Argo CD's repo-server renders manifests from the on-prem GitLab. The application controller reads the cluster Secret and argocd-cm, then calls the OpenShift API on port 6443 with the bearer token and checks the API's custom certificate against caData. The API authenticates the token as kube-system/team-argocd-manager, which has admin only in app-team-a and app-team-b; every other namespace and all cluster-scoped kinds are refused with 403.">
<!-- markdownlint-enable MD033 -->

*Argo CD never runs on OpenShift: OpenShift sees one ServiceAccount calling its API. The cluster Secret and the RoleBindings must name the same namespaces.*

```text
GIT              ARGO CD CLUSTER (external)                    OUR OPENSHIFT CLUSTER
GitLab      -->  argocd-repo-server                            kube-system: SA <team>-argocd-manager
                   | rendered manifests                          ^ authenticates as
                   v                                             |
                 application controller + server  -- HTTPS, token / TLS, caData -->  API server :6443
                   ^ credentials        ^ watch rules            | create, patch          | 403
                 cluster Secret (step 7) argocd-cm               v                        v
                 namespaces: a,b         respectRBAC: normal     app-team-a, app-team-b   everything else
                 no cluster scope                                RoleBinding -> admin     other namespaces,
                                                                                          cluster scope
```

The repo-server renders manifests from the on-prem GitLab. The controller and server read the cluster Secret, call `api.<cluster>.<domain>:6443` with the bearer token, and verify the custom certificate against `caData`. OpenShift maps the token to `system:serviceaccount:kube-system:<team>-argocd-manager`; RBAC allows `admin` only where a RoleBinding exists, and everything else returns 403.

## Prerequisites

Everything below must be true before the cluster is registered; the network path is the one most likely to need a ticket.

- [ ] **Network on-prem:** the Argo CD application-controller and argocd-server pods can open TCP 6443 to `api.<cluster>.<domain>:6443` (firewall rules, no proxy in between).
- [ ] **DNS:** the Argo CD cluster resolves `api.<cluster>.<domain>` to the same address our workstations use. The `server` URL must use the hostname on the custom certificate, never an IP or `api-int`.
- [ ] **Git access:** the Argo CD repo-server reaches the on-prem GitLab repo that holds the manifests. The target cluster is not involved in this hop.
- [ ] **Images:** every manifest Argo CD syncs pulls from an on-prem registry (the internal mirror or the GitLab registry).
- [ ] **Argo CD version:** supports `resource.respectRBAC` in `argocd-cm` (check that the docs for the version the Argo CD team runs list it).
- [ ] **Argo CD access:** someone with write access to the Argo CD namespace (`argocd` by default) on the Argo CD cluster, to create the cluster Secret and AppProject.
- [ ] **CA bundle:** our corporate root CA plus intermediates as PEM, verified with `curl --cacert ca.pem https://api.<cluster>.<domain>:6443/version`.
- [ ] **Namespaces exist:** cluster admins create the target namespaces and set any Pod Security / SCC needs. Argo CD cannot create or label namespaces in this design.
- [ ] **Cluster-admin session:** `oc login` as a cluster admin, from a workstation with oc, openssl and curl.

## Procedure: onboard a team on a cluster

Run these steps in order from one terminal, logged in as cluster admin. Each step writes its file into one working folder, so the folder is the record of the run. Steps 1–3 change the cluster; steps 4–7 only read from it and write local files. Heredocs with `<<EOF` expand the step 0 variables; heredocs with `<<'EOF'` create scripts exactly as written.

### Step 0: set variables and check access

Set these once per run. The ServiceAccount is always `<team>-argocd-manager` in `kube-system`.

```bash
export TEAM=team1                                  # lowercase, digits, '-'
export NAMESPACES="app-team-a app-team-b"          # space-separated
export API_URL=https://api.<cluster>.<domain>:6443 # hostname on the API cert
export CLUSTER_NAME=<cluster>
export SA_NS=kube-system
export SA_NAME=${TEAM}-argocd-manager
export ARGOCD_NS=argocd                            # namespace Argo CD runs in on its cluster: ask, not always argocd

export WORKDIR=~/argocd-onboard/${CLUSTER_NAME}-${TEAM}
mkdir -p "$WORKDIR" && cd "$WORKDIR"

# save the variables so a later shell can `source env.sh`
cat <<EOF > env.sh
export TEAM=${TEAM}
export NAMESPACES="${NAMESPACES}"
export API_URL=${API_URL}
export CLUSTER_NAME=${CLUSTER_NAME}
export SA_NS=${SA_NS}
export SA_NAME=${SA_NAME}
export ARGOCD_NS=${ARGOCD_NS}
export WORKDIR=${WORKDIR}
EOF

oc login "$API_URL"                 # as a cluster admin
oc whoami
oc auth can-i '*' '*' --all-namespaces
for ns in $NAMESPACES; do oc get namespace "$ns"; done
```

Expected: `can-i` prints `yes`, and every namespace exists. Create missing namespaces now; Argo CD cannot create them. In any later shell, `cd` into the folder and run `source env.sh` before a step.

### Step 1: create the ServiceAccount

```bash
cat <<EOF > 01-serviceaccount.yaml
apiVersion: v1
kind: ServiceAccount
metadata:
  name: ${SA_NAME}
  namespace: ${SA_NS}
  labels:
    app.kubernetes.io/part-of: argocd-external
    argocd-external/team: ${TEAM}
EOF

oc apply -f 01-serviceaccount.yaml
oc -n "$SA_NS" get serviceaccount "$SA_NAME"
```

Expected: `serviceaccount/<team>-argocd-manager created`, then the account listed.

### Step 2: create the long-lived token Secret

The annotation links the Secret to the ServiceAccount; the token controller then fills in `token` and `ca.crt`. Do not add this Secret to the ServiceAccount's `secrets` list.

```bash
cat <<EOF > 02-token-secret.yaml
apiVersion: v1
kind: Secret
metadata:
  name: ${SA_NAME}-token
  namespace: ${SA_NS}
  annotations:
    kubernetes.io/service-account.name: ${SA_NAME}
  labels:
    app.kubernetes.io/part-of: argocd-external
    argocd-external/team: ${TEAM}
type: kubernetes.io/service-account-token
EOF

oc apply -f 02-token-secret.yaml

# wait until the token controller has filled in the token
until oc -n "$SA_NS" get secret "${SA_NAME}-token" -o jsonpath='{.data.token}' | grep -q .; do
  echo "waiting for token..."; sleep 2
done
oc -n "$SA_NS" get secret "${SA_NAME}-token"
```

Expected: type `kubernetes.io/service-account-token` with `DATA 3` (`ca.crt`, `namespace`, `token`).

**Why a Secret, not `oc create token`.** Since OpenShift 4.16, the cluster no longer auto-creates a long-lived API token Secret for each ServiceAccount ([Red Hat docs](https://docs.redhat.com/es/documentation/openshift_container_platform/4.16/html/authentication_and_authorization/understanding-and-creating-service-accounts)). Kubernetes still supports a manually created token Secret when you need a token that never expires ([Kubernetes docs](https://v1-30.docs.kubernetes.io/docs/reference/access-authn-authz/service-accounts-admin)). Upstream Kubernetes treats a token Secret as auto-generated only when the SA's `secrets` field references it; anything else counts as manually created ([Kubernetes docs](https://v1-29.docs.kubernetes.io/docs/reference/access-authn-authz/service-accounts-admin)). Red Hat has a bug report, closed as Not a Bug, where customers upgrading to 4.16 saw some token Secrets removed ([OCPBUGS-54213](https://issues.redhat.com/browse/OCPBUGS-54213)), so check the Secret and the kubeconfig after every OpenShift upgrade.

### Step 3: grant admin in each target namespace

One RoleBinding per namespace binds the built-in `admin` ClusterRole to the ServiceAccount, in that namespace only.

```bash
: > 03-rolebindings.yaml
for ns in $NAMESPACES; do
cat <<EOF >> 03-rolebindings.yaml
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: ${SA_NAME}-admin
  namespace: ${ns}
  labels:
    app.kubernetes.io/part-of: argocd-external
    argocd-external/team: ${TEAM}
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: admin
subjects:
- kind: ServiceAccount
  name: ${SA_NAME}
  namespace: ${SA_NS}
EOF
done

oc apply -f 03-rolebindings.yaml
oc get rolebinding -A -l argocd-external/team="$TEAM"
```

Expected: one `<team>-argocd-manager-admin` RoleBinding in each namespace from step 0.

### Step 4: get the CA for the API certificate

Pick **one** option. 4A and 4B write `ca.pem` into the working folder; 4C uses no CA.

**4A. From the API URL itself.** The script keeps every certificate the API sends above its own server certificate: intermediates, plus the root if the server sends it. Confirm the printed fingerprints with the PKI team, because this trusts whatever the network returned.

```bash
cat <<'EOF' > get-api-ca.sh
#!/usr/bin/env bash
# Usage: ./get-api-ca.sh https://api.<cluster>.<domain>:6443 [ca.pem]
# Saves every certificate ABOVE the server cert (intermediates, and the root if sent).
set -euo pipefail
url="${1:?usage: $0 <api-url> [out.pem]}"; out="${2:-ca.pem}"
hp="${url#https://}"; hp="${hp%%/*}"; host="${hp%%:*}"
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT

{ openssl s_client -connect "$hp" -servername "$host" -showcerts </dev/null 2>/dev/null || true; } \
  | awk -v d="$tmp" '/BEGIN CERT/{n++; f=d"/c"n".pem"} f{print > f} /END CERT/{close(f); f=""}'
n=$(find "$tmp" -name 'c*.pem' | wc -l | tr -d ' ')
[ "$n" -gt 0 ] || { echo "ERROR: no certificates from $hp (DNS/firewall?)" >&2; exit 1; }

echo "Server sent $n certificate(s):"
for i in $(seq 1 "$n"); do
  echo "  [$i] $(openssl x509 -noout -subject -nameopt RFC2253 -in "$tmp/c$i.pem")"
  echo "      $(openssl x509 -noout -issuer  -nameopt RFC2253 -in "$tmp/c$i.pem")"
done

if [ "$n" -eq 1 ]; then
  cp "$tmp/c1.pem" "$out"
  echo "WARNING: only the server cert was sent; $out pins it and breaks at renewal. Use the corporate root file instead (step 4B)."
else
  : > "$out"
  for i in $(seq 2 "$n"); do cat "$tmp/c$i.pem" >> "$out"; done
  last="$tmp/c$n.pem"
  if [ "$(openssl x509 -noout -subject -nameopt RFC2253 -in "$last" | sed 's/^subject=//')" = \
       "$(openssl x509 -noout -issuer  -nameopt RFC2253 -in "$last" | sed 's/^issuer=//')" ]; then
    echo "Root CA included."
  else
    echo "NOTE: root not sent; $out holds intermediate(s) only. Works, but add the root (step 4B) before the intermediate rotates."
  fi
fi

echo "Wrote $out. Confirm these SHA-256 fingerprints with the PKI team:"
awk -v d="$tmp" '/BEGIN CERT/{n++; f=d"/o"n".pem"} f{print > f} /END CERT/{close(f); f=""}' "$out"
for f in "$tmp"/o*.pem; do
  echo "  $(openssl x509 -noout -subject -nameopt RFC2253 -in "$f")"
  echo "  $(openssl x509 -noout -fingerprint -sha256 -in "$f")"
done
EOF
chmod +x get-api-ca.sh

./get-api-ca.sh "$API_URL" ca.pem
```

**4B. From a file.** Use the corporate root plus intermediates as PEM, from the PKI team or from the cluster's trust bundle.

```bash
cp /path/to/corp-root-and-intermediates.pem ca.pem
# or, if the cluster already carries the corporate CA:
oc -n openshift-config get configmap user-ca-bundle -o jsonpath='{.data.ca-bundle\.crt}' > ca.pem
```

**4C. No CA (fallback).** Skip `ca.pem` and run step 5 with `INSECURE=true`. TLS is then not verified.

Check 4A or 4B before moving on. Any HTTP status (`200`, `401` or `403`) means TLS worked; a certificate error means `ca.pem` is wrong. Some curl builds reject a file that holds only intermediates even though `oc` accepts it; in that case step 6 is the check that counts.

```bash
curl -sS --cacert ca.pem -o /dev/null -w '%{http_code}\n' "$API_URL/version"
```

### Step 5: build the kubeconfig

```bash
cat <<'EOF' > build-kubeconfig.sh
#!/usr/bin/env bash
# Builds kubeconfig-<cluster>-<team>-argocd-manager from the token Secret and ca.pem.
# INSECURE=true skips the CA and writes insecure-skip-tls-verify instead.
set -euo pipefail
: "${SA_NAME:?run step 0}" "${SA_NS:?}" "${API_URL:?}" "${CLUSTER_NAME:?}" "${NAMESPACES:?}"
out="kubeconfig-${CLUSTER_NAME}-${SA_NAME}"

token="$(oc -n "$SA_NS" get secret "${SA_NAME}-token" -o jsonpath='{.data.token}' | base64 -d)"
[ -n "$token" ] || { echo "ERROR: token is empty (step 2)" >&2; exit 1; }

if [ "${INSECURE:-false}" = "true" ]; then
  tls="    insecure-skip-tls-verify: true"   # never together with a CA
else
  [ -s ca.pem ] || { echo "ERROR: ca.pem missing (step 4)" >&2; exit 1; }
  tls="    certificate-authority-data: $(base64 < ca.pem | tr -d '\n')"
fi
first_ns="${NAMESPACES%% *}"

umask 077
cat > "$out" <<KUBECONFIG
apiVersion: v1
kind: Config
clusters:
- name: ${CLUSTER_NAME}
  cluster:
    server: ${API_URL}
${tls}
users:
- name: ${SA_NAME}
  user:
    token: ${token}
contexts:
- name: ${SA_NAME}@${CLUSTER_NAME}
  context:
    cluster: ${CLUSTER_NAME}
    user: ${SA_NAME}
    namespace: ${first_ns}
current-context: ${SA_NAME}@${CLUSTER_NAME}
KUBECONFIG
echo "Wrote $out (mode 600). It holds a non-expiring token."
EOF
chmod +x build-kubeconfig.sh

./build-kubeconfig.sh                  # with ca.pem (4A or 4B)
# INSECURE=true ./build-kubeconfig.sh  # option 4C
```

### Step 6: verify the kubeconfig

```bash
cat <<'EOF' > verify-kubeconfig.sh
#!/usr/bin/env bash
# Checks the kubeconfig: TLS, identity, allowed and denied actions. Exit 1 on any failure.
set -uo pipefail
: "${SA_NAME:?run step 0}" "${SA_NS:?}" "${CLUSTER_NAME:?}" "${NAMESPACES:?}"
kc="kubeconfig-${CLUSTER_NAME}-${SA_NAME}"
k() { oc --kubeconfig "$kc" "$@"; }
fail=0
check() {
  local want="$1"; shift
  local got; got="$(k auth can-i "$@" 2>/dev/null)"
  if [ "$got" = "$want" ]; then echo "ok    can-i $* -> $got"
  else echo "FAIL  can-i $* -> ${got:-error} (expected $want)"; fail=1; fi
}

if k get --raw /version >/dev/null; then echo "ok    TLS + token"
else echo "FAIL  TLS or token (see error above)"; exit 1; fi

who="$(k whoami 2>/dev/null)"
if [ "$who" = "system:serviceaccount:${SA_NS}:${SA_NAME}" ]; then echo "ok    identity $who"
else echo "FAIL  identity ${who:-unknown}"; fail=1; fi

for ns in $NAMESPACES; do
  check yes create deployments.apps -n "$ns"
  check yes delete secrets -n "$ns"
done
check no list pods --all-namespaces
check no create namespaces
check no create clusterroles.rbac.authorization.k8s.io
exit $fail
EOF
chmod +x verify-kubeconfig.sh

./verify-kubeconfig.sh
```

Expected: every line starts with `ok`. Stop and fix anything marked `FAIL` before step 7.

### Step 7: generate the Argo CD cluster Secret

The script fills the cluster Secret from the kubeconfig, so the Argo CD team only applies it.

```bash
cat <<'EOF' > make-argocd-cluster-secret.sh
#!/usr/bin/env bash
# Writes the Argo CD cluster Secret for this team, filled from the kubeconfig.
set -euo pipefail
: "${SA_NAME:?run step 0}" "${TEAM:?}" "${API_URL:?}" "${CLUSTER_NAME:?}" "${NAMESPACES:?}"
kc="kubeconfig-${CLUSTER_NAME}-${SA_NAME}"
out="argocd-cluster-${CLUSTER_NAME}-${TEAM}.yaml"

token="$(oc config view --kubeconfig "$kc" --raw -o jsonpath='{.users[0].user.token}')"
cadata="$(oc config view --kubeconfig "$kc" --raw -o jsonpath='{.clusters[0].cluster.certificate-authority-data}')"
ns_csv="$(echo $NAMESPACES | tr ' ' ',')"
if [ -n "$cadata" ]; then
  tls="\"insecure\": false, \"caData\": \"${cadata}\""
else
  tls="\"insecure\": true"
fi

umask 077
cat > "$out" <<SECRET
apiVersion: v1
kind: Secret
metadata:
  name: cluster-${CLUSTER_NAME}-${TEAM}
  namespace: ${ARGOCD_NS:-argocd}
  labels:
    argocd.argoproj.io/secret-type: cluster
type: Opaque
stringData:
  name: ${CLUSTER_NAME}-${TEAM}
  server: ${API_URL}
  namespaces: ${ns_csv}
  clusterResources: "false"
  config: |
    {
      "bearerToken": "${token}",
      "tlsClientConfig": { ${tls} }
    }
SECRET
echo "Wrote $out. Hand it to the Argo CD team over a secure channel."
EOF
chmod +x make-argocd-cluster-secret.sh

./make-argocd-cluster-secret.sh
```

The cluster Secret follows the kubeconfig: with a CA it gets `"insecure": false` plus `caData`; a kubeconfig built with `INSECURE=true` gives `"insecure": true` and no `caData`.

Hand-off to the Argo CD team: `argocd-cluster-<cluster>-<team>.yaml`, plus the `argocd-cm` and AppProject settings in **Argo CD side** below. Both files in the working folder hold the token, so keep them as secrets.

**One team per cluster per Argo CD instance.** Argo CD keys a cluster by its `server` URL. A long-standing feature request asks it to allow several entries with the same URL and different service accounts ([argo-cd #5275](https://github.com/argoproj/argo-cd/issues/5275)). Until that is available in the version in use, a second team on the same cluster and the same Argo CD instance cannot get its own cluster Secret. Instead, add its namespaces to the existing team's RoleBindings and `namespaces` list, or give it a separate Argo CD instance.

## Argo CD side

The Argo CD team needs three objects in the Argo CD namespace (`argocd` by default): a cluster Secret, one `argocd-cm` setting, and an AppProject. Nothing is installed on the OpenShift cluster: Application and AppProject objects live only where Argo CD runs.

**1. Get the filled-in Secret.** Step 7 of the procedure writes it with the token and `caData` already in place. The YAML below shows its shape.

**2. Cluster Secret.** Setting `namespaces` makes Argo CD ignore cluster-level resources unless `clusterResources` is `"true"` ([Argo CD declarative setup](https://argo-cd.readthedocs.io/en/stable/operator-manual/declarative-setup/)).

```yaml
apiVersion: v1
kind: Secret
metadata:
  name: cluster-<cluster>-<team>
  namespace: argocd
  labels:
    argocd.argoproj.io/secret-type: cluster
type: Opaque
stringData:
  name: <cluster>-<team>
  server: https://api.<cluster>.<domain>:6443
  namespaces: app-team-a,app-team-b
  clusterResources: "false"
  config: |
    {
      "bearerToken": "<TOKEN>",
      "tlsClientConfig": {
        "insecure": false,
        "caData": "<CADATA>"
      }
    }
```

Fallback without the CA: `"insecure": true` and remove `caData`. The Kubernetes client rejects a config that sets both.

**3. `argocd-cm`: respect RBAC.** By default Argo CD watches every resource type it discovers. With `resource.respectRBAC` set, it skips types whose `list` call is forbidden; `strict` also confirms with a SelfSubjectAccessReview ([Argo CD declarative setup](https://argo-cd.readthedocs.io/en/stable/operator-manual/declarative-setup/)). Without it, a type the `admin` role cannot list (for example an operator CRD) breaks the cluster cache. Red Hat describes the same failure for a Route the role could not watch ([GITOPS-5955](https://issues.redhat.com/browse/GITOPS-5955)).

```yaml
# argocd-cm, data:
resource.respectRBAC: "normal"
```

This setting applies to every cluster that Argo CD manages, so the Argo CD owners must agree to it.

**4. AppProject.** Pin Applications to this cluster's namespaces and deny all cluster-scoped kinds.

```yaml
apiVersion: argoproj.io/v1alpha1
kind: AppProject
metadata:
  name: <team>-<cluster>
  namespace: argocd
spec:
  sourceRepos:
  - https://<gitlab-host>/<group>/<repo>.git
  destinations:
  - server: https://api.<cluster>.<domain>:6443
    namespace: app-team-a
  - server: https://api.<cluster>.<domain>:6443
    namespace: app-team-b
  clusterResourceWhitelist: []
```

**5. Many namespaces.** With `namespaces` set, Argo CD opens a separate list/watch per namespace. A long list can exceed the API server's idle connection limit; raise `ARGOCD_K8S_CLIENT_MAX_IDLE_CONNECTIONS` on the application controller ([Argo CD declarative setup](https://argo-cd.readthedocs.io/en/stable/operator-manual/declarative-setup/)).

## OpenShift-specific gotchas

Argo CD treats the cluster as plain Kubernetes, but OpenShift admission and the namespace-only `admin` role still apply. Anything below that Argo CD cannot do stays with cluster admins.

| Area | What happens | Who handles it |
| --- | --- | --- |
| SCCs | Pods get a UID, GID and SELinux labels from the namespace's allocated range ([Red Hat blog](https://www.redhat.com/en/blog/a-guide-to-openshift-and-uids)). The default `restricted-v2` SCC drops all capabilities and sets the seccomp profile to `runtime/default` ([OKD docs](https://docs.okd.io/4.22/authentication/managing-security-context-constraints.html)). Images that need root or a fixed UID fail. | App teams fix images; cluster admins grant an SCC to an app's ServiceAccount if approved. Argo CD cannot grant SCC use because its token lacks it |
| Namespaces | Namespaces are cluster-scoped, so Argo CD cannot create, label or annotate them. Do not use the `CreateNamespace=true` sync option | Cluster admins create namespaces and set Pod Security labels |
| ResourceQuota / LimitRange | The `admin` role can read these but not create or change them | Cluster admins |
| Cluster-scoped kinds | CRDs, ClusterRoles, webhooks, operator installs: denied by `clusterResources: "false"` and the AppProject. Apps that use custom resources need their CRDs installed first | Cluster admins, outside this Argo CD instance |
| Roles and RoleBindings | Argo CD can create them in its namespaces, but Kubernetes refuses any grant beyond what `admin` already holds | App manifests stay within `admin` |
| Routes | Routes are namespaced and covered by `admin`, so Argo CD can manage them. Wildcard ingress cert and Route TLS stay as today | No change |
| Operator CRDs in the namespace | Types `admin` cannot list are skipped once `resource.respectRBAC` is set; without it they break the cluster sync | Argo CD team sets `respectRBAC` |
| OpenShift upgrades | Check that `<team>-argocd-manager-token` still exists and the kubeconfig still authenticates (`source env.sh`, rerun step 6) | Our team, after each upgrade |
| API certificate changes | A new API cert from the same root keeps working; a new root CA or an issuer outside the bundle breaks TLS | Our team updates `caData` before the change |

## Operations

Day-two work is mostly adding namespaces and replacing the token. Neither needs a new ServiceAccount.

| Task | Steps (in the working folder, after `source env.sh`) |
| --- | --- |
| Add a namespace | Create the namespace, add it to `NAMESPACES` in `env.sh`, `source env.sh`, then rerun steps 3, 6 and 7. Send the new cluster Secret to the Argo CD team and have them add the namespace to the AppProject `destinations`. The token does not change |
| Remove a namespace | The Argo CD team removes it from the cluster Secret and the AppProject first. Then `oc -n <ns> delete rolebinding <team>-argocd-manager-admin` and remove it from `NAMESPACES` in `env.sh` |
| Rotate the token | `oc -n kube-system delete secret <team>-argocd-manager-token`, then rerun step 2 (recreates the Secret with a new token) and steps 5–7. The old token stops working when the Secret is deleted, so send the new cluster Secret straight away |
| Update the CA | Rerun steps 4–7 and send the new cluster Secret |
| Revoke all access | `oc delete -f 03-rolebindings.yaml -f 02-token-secret.yaml -f 01-serviceaccount.yaml`; the Argo CD team deletes the cluster Secret |
| After an OpenShift upgrade | Rerun step 6 |

### Troubleshooting

| Symptom | Likely cause | Check |
| --- | --- | --- |
| `x509: certificate signed by unknown authority` | Root or intermediate missing from `caData` | `./get-api-ca.sh "$API_URL" check.pem` and compare its issuers with `ca.pem` |
| `x509: certificate is valid for ..., not ...` | `server` uses an IP or `api-int`, not the name on the cert | Use `https://api.<cluster>.<domain>:6443` |
| `401 Unauthorized` | Token Secret deleted or regenerated | `oc -n kube-system get secret <team>-argocd-manager-token` |
| `... is forbidden: User "system:serviceaccount:kube-system:<team>-argocd-manager" cannot ...` | Namespace missing a RoleBinding, or a cluster-scoped kind in the app | `oc auth can-i --as=system:serviceaccount:kube-system:<team>-argocd-manager <verb> <kind> -n <ns>` |
| Cluster shows a sync or cache error for a resource type | `respectRBAC` not set, or the type is cluster-scoped | Confirm `resource.respectRBAC` in `argocd-cm` |
| Pods rejected, or crash on file permissions | Image needs root or a fixed UID under `restricted-v2` | `oc -n <ns> get pod <pod> -o jsonpath='{.metadata.annotations.openshift\.io/scc}'`; fix the image or request an SCC |
| Dial timeout | Firewall or DNS on-prem | From an Argo CD pod: `curl -k https://api.<cluster>.<domain>:6443/version` |

## Diagram sources

The figure in "How it works" is drawn on `docs/diagrams/runbook-architecture/source.html` with
[diagram-kit](https://github.com/ephico2real2/diagram-kit) v0.2.6. `.github/workflows/diagrams.yaml` checks the page,
renders `architecture.light.png` beside it, and rebuilds `manual-runbook.html` with the PNG inside, on every push to
`main` that changes them. To render it yourself:

```sh
python3 -m venv .venv
.venv/bin/pip install "diagram-kit @ git+https://github.com/ephico2real2/diagram-kit@v0.2.6"
.venv/bin/playwright install chromium
.venv/bin/diagram-render docs/diagrams/runbook-architecture/source.html docs/diagrams/runbook-architecture architecture
tools/build-manual-runbook-html.sh
```

The page, the PNG, the text version above and `manual-runbook.html` change together, in one commit.

## Sources

- [Argo CD: Declarative setup (cluster Secrets, respectRBAC)](https://argo-cd.readthedocs.io/en/stable/operator-manual/declarative-setup/)
- [Argo CD: argocd cluster add (--namespace, --cluster-resources)](https://argo-cd.readthedocs.io/en/stable/user-guide/commands/argocd_cluster_add/)
- [Argo CD: Security (argocd-manager account, token rotation)](https://argo-cd.readthedocs.io/en/stable/operator-manual/security/)
- [argo-cd #5275: several cluster entries for one API URL](https://github.com/argoproj/argo-cd/issues/5275)
- [Red Hat GITOPS-5955: respectRBAC background](https://issues.redhat.com/browse/GITOPS-5955)
- [devopscube: Configure multiple Kubernetes clusters in Argo CD](https://devopscube.com/configure-multiple-kubernetes-clusters-argo-cd/)
- [guifreelife: Kubeconfig for OpenShift service accounts](https://guifreelife.com/blog/2025/04/09/Kubeconfig-for-OpenShift-Service-Accounts/)
- [Red Hat: Understanding and creating service accounts (4.16)](https://docs.redhat.com/es/documentation/openshift_container_platform/4.16/html/authentication_and_authorization/understanding-and-creating-service-accounts)
- [Kubernetes 1.29: Managing service accounts (auto-generated vs manual tokens)](https://v1-29.docs.kubernetes.io/docs/reference/access-authn-authz/service-accounts-admin)
- [Kubernetes 1.30: Managing service accounts (manual token Secrets)](https://v1-30.docs.kubernetes.io/docs/reference/access-authn-authz/service-accounts-admin)
- [Red Hat OCPBUGS-54213: token Secret removal on 4.16 upgrade](https://issues.redhat.com/browse/OCPBUGS-54213)
- [Red Hat blog: A guide to OpenShift and UIDs](https://www.redhat.com/en/blog/a-guide-to-openshift-and-uids)
- [OKD: Managing security context constraints](https://docs.okd.io/4.22/authentication/managing-security-context-constraints.html)

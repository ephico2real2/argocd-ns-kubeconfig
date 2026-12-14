#!/usr/bin/env bash
# make-argocd-kubeconfig.sh
#
# Namespace-scoped kubeconfig for an external (open source) Argo CD that manages
# an OpenShift cluster as a plain Kubernetes cluster.
#
# Steps the script runs, in order (run as cluster admin):
#   1. ServiceAccount  <team>-argocd-manager            in kube-system
#   2. Token Secret    <team>-argocd-manager-token      in kube-system
#                      (type kubernetes.io/service-account-token, manually created => no expiry)
#   3. RoleBinding     <team>-argocd-manager-admin      in each target namespace
#                      (ClusterRole "admin" via RoleBinding: no cluster-admin, no ClusterRoleBinding)
#   3b. ClusterRole    <team>-argocd-manager-read-all   get/list/watch on every type, bound by
#                      RoleBinding <team>-argocd-manager-read-all in each target namespace, so
#                      Argo CD can list operator types (monitoring, metal3, ...) that "admin" lacks;
#       RoleBinding    <team>-argocd-manager-<role>     for each --extra-roles ClusterRole
#                      (default: monitoring-edit)
#       ClusterRole    <team>-argocd-manager-sealed-secrets  every verb on every bitnami.com
#                      type (SealedSecrets), bound by RoleBinding of the same name in each
#                      target namespace, so Argo CD can apply SealedSecrets and Roles that
#                      grant bitnami.com rights (RBAC only lets it grant what it holds)
#   4. CA bundle       --ca-from-server (default) | --ca-file FILE | --insecure
#   5. kubeconfig      token + CA (or insecure-skip-tls-verify)
#   6. Verify          TLS, identity, allowed and denied actions
#   7. Argo CD Secret  argocd-cluster-<cluster>-<team>.yaml, for the namespace given by
#                      --destination on the Argo CD cluster
#
# Two clusters: run this logged in to the cluster Argo CD deploys INTO; then apply
# the Secret it writes to the cluster where Argo CD RUNS, in the --destination namespace.
#
# Modes:
#   default        steps 1-7
#   --render       print the manifests for steps 1-3 only; change nothing
#   --skip-apply   steps 1-3 already applied; run steps 4-7
#
# Requires: oc (or KUBECTL=kubectl), base64; openssl for --ca-from-server.

set -euo pipefail

TEAM="${TEAM:-}"
SA_NAMESPACE="${SA_NAMESPACE:-kube-system}"
NAMESPACES="${NAMESPACES:-}"
ROLE="${ROLE:-admin}"
READ_ALL="${READ_ALL:-yes}"                     # yes | no: step 3b read-all role
EXTRA_ROLES="${EXTRA_ROLES-monitoring-edit}"    # comma-separated ClusterRoles; "" for none
SEALED_SECRETS="${SEALED_SECRETS:-yes}"         # yes | no: step 3b full rights on bitnami.com
API_SERVER="${API_SERVER:-}"
CLUSTER_NAME="${CLUSTER_NAME:-}"
CA_MODE="${CA_MODE:-}"            # server | file | insecure (default: file if CA_FILE set, else server)
CA_FILE="${CA_FILE:-}"
OUT="${OUT:-}"
DESTINATION="${DESTINATION:-${ARGOCD_NS:-}}"   # namespace Argo CD runs in; no default on purpose
KUBECTL="${KUBECTL:-oc}"
MODE="apply"

usage() {
  cat <<'EOF'
Usage: make-argocd-kubeconfig.sh -t TEAM -n ns1,ns2[,...] -d ARGOCD_NAMESPACE [options]

Run it logged in to the cluster Argo CD deploys into. Apply the Secret it writes to
the cluster where Argo CD runs.

Required:
  -t, --team NAME          Team name; ServiceAccount becomes <team>-argocd-manager
  -n, --namespaces LIST    Comma-separated namespaces Argo CD may manage
  -d, --destination NS     Namespace Argo CD runs in, on the Argo CD cluster (often
                           argocd): the cluster Secret's namespace; the kubeconfig
                           does not use it

CA (pick one; default --ca-from-server):
      --ca-from-server     Pull the CA chain from the API URL itself (openssl s_client)
      --ca-file FILE       Use this PEM file (corporate root + intermediates)
      --insecure           No CA; insecure-skip-tls-verify: true

Options:
  -s, --server URL         API URL (default: server of your current context)
  -c, --cluster-name NAME  Cluster name in the kubeconfig (default: from API host)
  -o, --out FILE           Output kubeconfig (default: kubeconfig-<cluster>-<team>-argocd-manager)
      --sa-namespace NS    Where the ServiceAccount lives (default: kube-system)
      --role CLUSTERROLE   ClusterRole bound in each namespace (default: admin)
      --extra-roles LIST   More ClusterRoles bound in each namespace, comma-separated
                           (default: monitoring-edit; "" for none)
      --no-read-all        Skip the read-all ClusterRole and its RoleBindings
      --no-sealed-secrets  Skip the sealed-secrets ClusterRole (all verbs on
                           bitnami.com) and its RoleBindings
      --render             Print the manifests only; change nothing
      --skip-apply         Manifests already applied; build + verify the kubeconfig only
  -h, --help
EOF
}

die()  { echo "ERROR: $*" >&2; exit 1; }
info() { echo ">> $*" >&2; }
step() { echo >&2; echo "== Step $*" >&2; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    -t|--team)         TEAM="$2"; shift 2 ;;
    -n|--namespaces)   NAMESPACES="$2"; shift 2 ;;
    -s|--server)       API_SERVER="$2"; shift 2 ;;
    -c|--cluster-name) CLUSTER_NAME="$2"; shift 2 ;;
    --ca-from-server)  CA_MODE="server"; shift ;;
    --ca-file)         CA_MODE="file"; CA_FILE="$2"; shift 2 ;;
    --insecure)        CA_MODE="insecure"; shift ;;
    -o|--out)          OUT="$2"; shift 2 ;;
    -d|--destination|--argocd-namespace) DESTINATION="$2"; shift 2 ;;
    --sa-namespace)    SA_NAMESPACE="$2"; shift 2 ;;
    --role)            ROLE="$2"; shift 2 ;;
    --extra-roles)     EXTRA_ROLES="$2"; shift 2 ;;
    --no-read-all)     READ_ALL="no"; shift ;;
    --no-sealed-secrets) SEALED_SECRETS="no"; shift ;;
    --render)          MODE="render"; shift ;;
    --skip-apply)      MODE="skip-apply"; shift ;;
    -h|--help)         usage; exit 0 ;;
    *) usage >&2; die "unknown argument: $1" ;;
  esac
done

[[ -n "$TEAM" ]]       || { usage >&2; die "--team is required"; }
if [[ -z "$CA_MODE" ]]; then
  if [[ -n "$CA_FILE" ]]; then CA_MODE="file"; else CA_MODE="server"; fi
fi
[[ -n "$NAMESPACES" ]] || { usage >&2; die "--namespaces is required"; }
if [[ "$MODE" != "render" ]]; then
  [[ -n "$DESTINATION" ]] || { usage >&2; die "--destination is required: the namespace Argo CD runs in on the Argo CD cluster (for example argocd)"; }
  [[ "$DESTINATION" =~ ^[a-z0-9]([-a-z0-9]*[a-z0-9])?$ ]] \
    || die "destination '$DESTINATION' is not a valid namespace name"
fi
[[ "$TEAM" =~ ^[a-z0-9]([-a-z0-9]*[a-z0-9])?$ ]] \
  || die "team '$TEAM' must be lowercase letters, digits and '-' (DNS-1123)"

SA_NAME="${TEAM}-argocd-manager"
TOKEN_SECRET="${SA_NAME}-token"
BINDING_NAME="${SA_NAME}-${ROLE}"
IFS=',' read -r -a NS_LIST <<< "${NAMESPACES// /}"
IFS=',' read -r -a EXTRA_LIST <<< "${EXTRA_ROLES// /}"
READ_ALL_ROLE="${SA_NAME}-read-all"
SEALED_ROLE="${SA_NAME}-sealed-secrets"

# ---------------------------------------------------------------------------
# Manifests (steps 1-3)
# ---------------------------------------------------------------------------
manifest_sa() {
  cat <<EOF
# Step 1: ServiceAccount used by the external Argo CD
apiVersion: v1
kind: ServiceAccount
metadata:
  name: ${SA_NAME}
  namespace: ${SA_NAMESPACE}
  labels:
    app.kubernetes.io/name: ${SA_NAME}
    app.kubernetes.io/part-of: argocd-external
    argocd-external/team: ${TEAM}
EOF
}

manifest_token() {
  cat <<EOF
# Step 2: manually created token Secret. The token does not expire and is not
# subject to auto-generated-token cleanup. Delete this Secret to revoke it.
# Do NOT list it under the ServiceAccount's .secrets field.
apiVersion: v1
kind: Secret
metadata:
  name: ${TOKEN_SECRET}
  namespace: ${SA_NAMESPACE}
  annotations:
    kubernetes.io/service-account.name: ${SA_NAME}
  labels:
    app.kubernetes.io/part-of: argocd-external
    argocd-external/team: ${TEAM}
type: kubernetes.io/service-account-token
EOF
}

manifest_bindings() {
  local ns first=1
  for ns in "${NS_LIST[@]}"; do
    [[ -n "$ns" ]] || continue
    [[ $first -eq 1 ]] || echo "---"
    first=0
    cat <<EOF
# Step 3: '${ROLE}' in namespace ${ns} only (ClusterRole referenced by a namespaced RoleBinding)
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: ${BINDING_NAME}
  namespace: ${ns}
  labels:
    app.kubernetes.io/part-of: argocd-external
    argocd-external/team: ${TEAM}
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: ${ROLE}
subjects:
- kind: ServiceAccount
  name: ${SA_NAME}
  namespace: ${SA_NAMESPACE}
EOF
  done
}

# Step 3b: read-all ClusterRole + extra RoleBindings
manifest_read_all_role() {
  cat <<EOF
# Step 3b: read every type. Bound only by RoleBindings below, so it reads
# inside those namespaces only; writes still come from '${ROLE}'.
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: ${READ_ALL_ROLE}
  labels:
    app.kubernetes.io/part-of: argocd-external
    argocd-external/team: ${TEAM}
rules:
- apiGroups: ["*"]
  resources: ["*"]
  verbs: ["get", "list", "watch"]
EOF
}

manifest_role_bindings() {  # clusterrole [binding-name] -> RoleBinding in every namespace
  local role="$1" name="${2:-${SA_NAME}-$1}" ns first=1
  for ns in "${NS_LIST[@]}"; do
    [[ -n "$ns" ]] || continue
    [[ $first -eq 1 ]] || echo "---"
    first=0
    cat <<EOF
# Step 3b: '${role}' in namespace ${ns} only
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: ${name}
  namespace: ${ns}
  labels:
    app.kubernetes.io/part-of: argocd-external
    argocd-external/team: ${TEAM}
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: ${role}
subjects:
- kind: ServiceAccount
  name: ${SA_NAME}
  namespace: ${SA_NAMESPACE}
EOF
  done
}

manifest_sealed_role() {
  cat <<EOF
# Step 3b: every verb on every bitnami.com type (SealedSecrets). Bound only by
# RoleBindings below, so it applies inside those namespaces only. "*" lets Argo CD
# also apply app Roles that grant bitnami.com rights, wildcards included.
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: ${SEALED_ROLE}
  labels:
    app.kubernetes.io/part-of: argocd-external
    argocd-external/team: ${TEAM}
rules:
- apiGroups: ["bitnami.com"]
  resources: ["*"]
  verbs: ["*"]
EOF
}

manifest_extra() {
  local role first=1
  if [[ "$READ_ALL" == "yes" ]]; then
    manifest_read_all_role; echo "---"; manifest_role_bindings "$READ_ALL_ROLE" "$READ_ALL_ROLE"; first=0
  fi
  if [[ "$SEALED_SECRETS" == "yes" ]]; then
    [[ $first -eq 1 ]] || echo "---"
    manifest_sealed_role; echo "---"; manifest_role_bindings "$SEALED_ROLE" "$SEALED_ROLE"; first=0
  fi
  for role in "${EXTRA_LIST[@]}"; do
    [[ -n "$role" ]] || continue
    [[ $first -eq 1 ]] || echo "---"
    first=0
    manifest_role_bindings "$role"
  done
}

if [[ "$MODE" == "render" ]]; then
  manifest_sa; echo "---"; manifest_token; echo "---"; manifest_bindings
  extra="$(manifest_extra)"; [[ -z "$extra" ]] || { echo "---"; echo "$extra"; }
  exit 0
fi

command -v "$KUBECTL" >/dev/null || die "'$KUBECTL' not found (set KUBECTL=kubectl to use kubectl)"
command -v base64 >/dev/null     || die "base64 not found"

b64enc() { base64 | tr -d '\n'; }
b64dec() { base64 -d; }

# ---------------------------------------------------------------------------
# Cluster facts
# ---------------------------------------------------------------------------
if [[ -z "$API_SERVER" ]]; then
  API_SERVER="$("$KUBECTL" config view --minify -o jsonpath='{.clusters[0].cluster.server}')"
  [[ -n "$API_SERVER" ]] || die "could not read API server from current context; pass --server"
fi
[[ "$API_SERVER" == https://* ]] || API_SERVER="https://${API_SERVER}"
HOST_PORT="${API_SERVER#https://}"; HOST_PORT="${HOST_PORT%%/*}"
API_HOST="${HOST_PORT%%:*}"
[[ "$HOST_PORT" == *:* ]] || HOST_PORT="${HOST_PORT}:443"

if [[ -z "$CLUSTER_NAME" ]]; then
  CLUSTER_NAME="${API_HOST#api.}"
fi
OUT="${OUT:-kubeconfig-${CLUSTER_NAME}-${SA_NAME}}"

info "API server : $API_SERVER"
info "Cluster    : $CLUSTER_NAME"
info "Identity   : system:serviceaccount:${SA_NAMESPACE}:${SA_NAME}"
info "Namespaces : ${NS_LIST[*]}  (ClusterRole '${ROLE}' via RoleBinding)"
info "CA source  : $CA_MODE${CA_FILE:+ ($CA_FILE)}"
info "Destination: namespace '${DESTINATION}' on the Argo CD cluster (for the cluster Secret)"

umask 077
WORKDIR="$(mktemp -d)"
trap 'rm -rf "$WORKDIR"' EXIT

# ---------------------------------------------------------------------------
# Steps 1-3: apply
# ---------------------------------------------------------------------------
if [[ "$MODE" == "apply" ]]; then
  missing=()
  for ns in "${NS_LIST[@]}"; do
    "$KUBECTL" get namespace "$ns" >/dev/null 2>&1 || missing+=("$ns")
  done
  [[ ${#missing[@]} -eq 0 ]] || die "namespace(s) not found: ${missing[*]} (create them first)"

  step "1: ServiceAccount ${SA_NAMESPACE}/${SA_NAME}"
  manifest_sa | "$KUBECTL" apply -f - >&2

  step "2: token Secret ${SA_NAMESPACE}/${TOKEN_SECRET}"
  manifest_token | "$KUBECTL" apply -f - >&2

  step "3: RoleBindings '${BINDING_NAME}' -> ClusterRole '${ROLE}'"
  manifest_bindings | "$KUBECTL" apply -f - >&2

  extra="$(manifest_extra)"
  if [[ -n "$extra" ]]; then
    step "3b: read-all '${READ_ALL}', sealed-secrets '${SEALED_SECRETS}', extra roles '${EXTRA_ROLES:-none}'"
    for role in "${EXTRA_LIST[@]}"; do
      if [[ -n "$role" ]] && ! "$KUBECTL" get clusterrole "$role" >/dev/null 2>&1; then
        die "ClusterRole '$role' not found (check --extra-roles)"
      fi
    done
    printf '%s\n' "$extra" | "$KUBECTL" apply -f - >&2
  fi
else
  "$KUBECTL" -n "$SA_NAMESPACE" get serviceaccount "$SA_NAME" >/dev/null 2>&1 \
    || die "ServiceAccount ${SA_NAMESPACE}/${SA_NAME} not found; apply steps 1-3 first"
fi

info "Waiting for the token controller to fill ${SA_NAMESPACE}/${TOKEN_SECRET}"
TOKEN_B64=""
for _ in $(seq 1 30); do
  TOKEN_B64="$("$KUBECTL" -n "$SA_NAMESPACE" get secret "$TOKEN_SECRET" \
                -o jsonpath='{.data.token}' 2>/dev/null || true)"
  [[ -n "$TOKEN_B64" ]] && break
  sleep 2
done
[[ -n "$TOKEN_B64" ]] || die "token never populated in ${SA_NAMESPACE}/${TOKEN_SECRET}"
TOKEN="$(printf '%s' "$TOKEN_B64" | b64dec)"

# ---------------------------------------------------------------------------
# Step 4: CA
# ---------------------------------------------------------------------------
step "4: CA ($CA_MODE)"
CA_BUNDLE="$WORKDIR/ca-bundle.crt"
: > "$CA_BUNDLE"

subject_of() { openssl x509 -noout -subject -nameopt RFC2253 -in "$1" | sed 's/^subject=//'; }
issuer_of()  { openssl x509 -noout -issuer  -nameopt RFC2253 -in "$1" | sed 's/^issuer=//'; }

case "$CA_MODE" in
  file)
    [[ -r "$CA_FILE" ]] || die "cannot read --ca-file $CA_FILE"
    grep -q 'BEGIN CERTIFICATE' "$CA_FILE" || die "$CA_FILE has no PEM certificate"
    cat "$CA_FILE" > "$CA_BUNDLE"
    info "Using $CA_FILE"
    ;;

  server)
    command -v openssl >/dev/null || die "openssl is needed for --ca-from-server"
    info "Fetching the chain served by ${HOST_PORT} (SNI ${API_HOST})"
    openssl s_client -connect "$HOST_PORT" -servername "$API_HOST" -showcerts </dev/null \
      > "$WORKDIR/chain.txt" 2>/dev/null || true
    # split every PEM block into cert-N.pem (cert-1 = server/leaf cert)
    awk -v dir="$WORKDIR" '
      /-----BEGIN CERTIFICATE-----/ { n++; f = dir "/cert-" n ".pem" }
      f { print > f }
      /-----END CERTIFICATE-----/   { close(f); f = "" }
    ' "$WORKDIR/chain.txt"
    count=$(find "$WORKDIR" -name 'cert-*.pem' | wc -l | tr -d ' ')
    [[ "$count" -gt 0 ]] || die "no certificates received from ${HOST_PORT}; check DNS/firewall, or use --ca-file"

    info "Server sent $count certificate(s):"
    for i in $(seq 1 "$count"); do
      info "  [$i] subject: $(subject_of "$WORKDIR/cert-$i.pem")"
      info "      issuer : $(issuer_of  "$WORKDIR/cert-$i.pem")"
    done

    if [[ "$count" -eq 1 ]]; then
      # Only the server cert was sent. Trusting it pins this exact cert.
      cat "$WORKDIR/cert-1.pem" > "$CA_BUNDLE"
      info "WARNING: only the server cert was sent; the kubeconfig will pin it."
      info "         It breaks when the API cert is renewed. Prefer --ca-file with the corporate root."
    else
      # Trust everything above the leaf: intermediates (+ root if the server sends it)
      for i in $(seq 2 "$count"); do cat "$WORKDIR/cert-$i.pem" >> "$CA_BUNDLE"; done
      last="$WORKDIR/cert-$count.pem"
      if [[ "$(subject_of "$last")" == "$(issuer_of "$last")" ]]; then
        info "Root CA included: $(subject_of "$last")"
      else
        info "NOTE: the server did not send its root; trusting the intermediate(s)."
        info "      This works, but breaks if the intermediate is replaced."
        info "      Root that signed it: $(issuer_of "$last")"
      fi
    fi
    info "Confirm these fingerprints with your PKI team before trusting them:"
    awk -v dir="$WORKDIR" '
      /-----BEGIN CERTIFICATE-----/ { n++; f = dir "/b-" n ".pem" }
      f { print > f }
      /-----END CERTIFICATE-----/   { close(f); f = "" }
    ' "$CA_BUNDLE"
    for b in "$WORKDIR"/b-*.pem; do
      info "  $(openssl x509 -noout -fingerprint -sha256 -in "$b") $(subject_of "$b")"
    done
    ;;

  insecure)
    info "TLS verification disabled (insecure-skip-tls-verify: true); no CA is written"
    ;;

  *) die "unknown CA mode: $CA_MODE" ;;
esac

# ---------------------------------------------------------------------------
# Step 5: kubeconfig
# ---------------------------------------------------------------------------
step "5: kubeconfig $OUT"
USER_NAME="${SA_NAME}@${CLUSTER_NAME}"
CTX_NAME="${SA_NAME}@${CLUSTER_NAME}"

if [[ "$CA_MODE" == "insecure" ]]; then
  # A kubeconfig may NOT carry both a CA and insecure-skip-tls-verify.
  CLUSTER_TLS="    insecure-skip-tls-verify: true"
else
  CLUSTER_TLS="    certificate-authority-data: $(b64enc < "$CA_BUNDLE")"
fi

cat > "$OUT" <<EOF
apiVersion: v1
kind: Config
clusters:
- name: ${CLUSTER_NAME}
  cluster:
    server: ${API_SERVER}
${CLUSTER_TLS}
users:
- name: ${USER_NAME}
  user:
    token: ${TOKEN}
contexts:
- name: ${CTX_NAME}
  context:
    cluster: ${CLUSTER_NAME}
    user: ${USER_NAME}
    namespace: ${NS_LIST[0]}
current-context: ${CTX_NAME}
EOF
chmod 600 "$OUT"
info "Wrote $OUT (mode 600)"

# ---------------------------------------------------------------------------
# Step 6: verify (uses only the new kubeconfig)
# ---------------------------------------------------------------------------
step "6: verify"
K=("$KUBECTL" --kubeconfig "$OUT")

if ! "${K[@]}" get --raw /version >/dev/null 2>"$WORKDIR/err"; then
  cat "$WORKDIR/err" >&2
  die "kubeconfig failed. For a TLS error, check the issuer with:
       openssl s_client -connect ${HOST_PORT} -servername ${API_HOST} -showcerts </dev/null
       then re-run with --ca-file <corporate root + intermediates>."
fi
info "TLS + token OK"

who="$("${K[@]}" auth whoami -o jsonpath='{.status.userInfo.username}' 2>/dev/null \
       || "${K[@]}" whoami 2>/dev/null || echo '?')"
info "Authenticated as: $who"

check() {  # expect, description, can-i args...
  local expect="$1" desc="$2"; shift 2
  local got
  got="$("${K[@]}" auth can-i "$@" 2>/dev/null || true)"
  if [[ "$got" == "$expect" ]]; then
    printf '   ok    %-45s -> %s\n' "$desc" "$got" >&2
  else
    printf '   WARN  %-45s -> %s (expected %s)\n' "$desc" "$got" "$expect" >&2
  fi
}

# can-i resolves a type through discovery, so it answers "no" for a type that is not
# installed; check SealedSecrets only where the CRD exists (asked as the admin running this).
HAVE_SEALED_CRD="no"
if [[ "$SEALED_SECRETS" == "yes" ]]; then
  if "$KUBECTL" get crd sealedsecrets.bitnami.com >/dev/null 2>&1; then
    HAVE_SEALED_CRD="yes"
  else
    printf '   skip  %-45s -> %s\n' "sealedsecrets checks" "CRD sealedsecrets.bitnami.com not installed" >&2
  fi
fi

for ns in "${NS_LIST[@]}"; do
  check yes "create deployments.apps in $ns" create deployments.apps -n "$ns"
  check yes "delete secrets in $ns"           delete secrets -n "$ns"
  if [[ "$READ_ALL" == "yes" ]]; then
    check yes "list podtemplates in $ns"       list podtemplates -n "$ns"
  fi
  if [[ "$SEALED_SECRETS" == "yes" && "$HAVE_SEALED_CRD" == "yes" ]]; then
    check yes "create sealedsecrets in $ns"    create sealedsecrets.bitnami.com -n "$ns"
    check yes "delete sealedsecrets in $ns"    delete sealedsecrets.bitnami.com -n "$ns"
  fi
  for role in "${EXTRA_LIST[@]}"; do
    if [[ "$role" == "monitoring-edit" ]]; then
      check yes "create podmonitors in $ns" create podmonitors.monitoring.coreos.com -n "$ns"
    fi
  done
done
check no "list pods in all namespaces"         list pods --all-namespaces
check no "create clusterroles (cluster-scope)" create clusterroles.rbac.authorization.k8s.io
check no "create namespaces"                   create namespaces

# ---------------------------------------------------------------------------
# Step 7: Argo CD cluster Secret
# ---------------------------------------------------------------------------
step "7: Argo CD cluster Secret"
SECRET_OUT="argocd-cluster-${CLUSTER_NAME}-${TEAM}.yaml"
NS_CSV="$(IFS=,; echo "${NS_LIST[*]}")"
if [[ "$CA_MODE" == "insecure" ]]; then
  ARGO_TLS='"insecure": true'
else
  ARGO_TLS="\"insecure\": false, \"caData\": \"$(b64enc < "$CA_BUNDLE")\""
fi
cat > "$SECRET_OUT" <<EOF
apiVersion: v1
kind: Secret
metadata:
  name: cluster-${CLUSTER_NAME}-${TEAM}
  namespace: ${DESTINATION}
  labels:
    argocd.argoproj.io/secret-type: cluster
type: Opaque
stringData:
  name: ${CLUSTER_NAME}-${TEAM}
  server: ${API_SERVER}
  namespaces: ${NS_CSV}
  clusterResources: "false"
  config: |
    {
      "bearerToken": "${TOKEN}",
      "tlsClientConfig": { ${ARGO_TLS} }
    }
EOF
chmod 600 "$SECRET_OUT"
info "Wrote $SECRET_OUT (mode 600)"

info "Done. $OUT and $SECRET_OUT contain a non-expiring token: store them as secrets."
info "Next, on the cluster where Argo CD runs:"
info "  oc --context <argocd-cluster> apply -f $SECRET_OUT     # lands in namespace ${DESTINATION}"

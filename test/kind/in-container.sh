#!/usr/bin/env bash
# Runs runbook steps 1-7 (extracted from manual-runbook.md) against the target kind
# cluster, from a container on the "kind" Docker network, so the same API URL
# works here and from the Argo CD pods in the hub cluster.
#
# Inputs (env): API_URL, TEAM, CLUSTER_NAME, HOST_UID, HOST_GID
# Mounted at /out: steps/ (extracted), work/ (oc shim, admin kubeconfig, kind CA,
#                  make-argocd-kubeconfig.sh)
# Writes: /out/harness-results.txt, /out/work/secret-{cafile,server,insecure}.yaml (manual runbook)
#         and /out/work/secret-script-{cafile,insecure,server}.yaml (make-argocd-kubeconfig.sh)
set -uo pipefail

R=/out/harness-results.txt
: > "$R"
pass() { echo "PASS  $*" | tee -a "$R"; }
fail() { echo "FAIL  $*" | tee -a "$R"; }
run()  { local label="$1"; shift; echo; echo "--- $label"; if "$@"; then pass "$label"; else fail "$label"; return 1; fi; }
finish() { chown -R "${HOST_UID:-0}:${HOST_GID:-0}" /out 2>/dev/null || true; grep -q '^FAIL' "$R" && exit 1; exit 0; }
trap finish EXIT

export PATH=/out/work:$PATH                       # `oc` = kubectl shim
export KUBECONFIG=/out/work/admin.kubeconfig      # kind admin, as cluster admin would be
export NAMESPACES="app-team-a app-team-b"
export SA_NS=kube-system
export SA_NAME=${TEAM}-argocd-manager
export ARGOCD_NS=argocd
S=/out/steps
SECRET="argocd-cluster-${CLUSTER_NAME}-${TEAM}.yaml"

mkdir -p /out/run && cd /out/run || exit 1

# --- steps 1-3: objects on the target cluster -------------------------------
run "step 1: ServiceAccount ${SA_NAME} in kube-system" bash "$S/step1.sh" || exit 1
run "step 2: token Secret filled by the token controller" bash "$S/step2.sh" || exit 1
run "step 3: RoleBindings in ${NAMESPACES}" bash "$S/step3.sh" || exit 1

# --- variant 1: CA from a file (step 4B) -------------------------------------
cp /out/work/kind-ca.crt ca.pem
code="$(bash "$S/step4-check.sh" 2>&1)"
if [[ "$code" =~ ^(200|401|403)$ ]]; then pass "step 4 curl check with CA file -> HTTP $code"
else fail "step 4 curl check with CA file -> $code"; fi
run "step 5: kubeconfig (CA file)" bash "$S/step5.sh"
run "step 6: verify (CA file)" bash "$S/step6.sh"
if run "step 7: cluster Secret (CA file)" bash "$S/step7.sh"; then
  cp "$SECRET" /out/work/secret-cafile.yaml
  if grep -q '"insecure": false' "$SECRET" && grep -q '"caData"' "$SECRET"; then
    pass "CA-file Secret has insecure=false + caData"
  else fail "CA-file Secret has insecure=false + caData"; fi
fi

# --- variant 2: CA from the API URL (step 4A) --------------------------------
# kind's API server sends only its server cert, so the runbook's script should
# warn that it pins the server cert. That is the expected path here.
rm -f ca.pem
echo; echo "--- step 4A: CA from the API URL"
out4a="$(bash "$S/step4a.sh" 2>&1)"; rc=$?
echo "$out4a"
if [ $rc -eq 0 ] && [ -s ca.pem ] && echo "$out4a" | grep -q 'WARNING: only the server cert'; then
  pass "step 4A fetched the cert from the API URL and warned about pinning"
else fail "step 4A (rc=$rc)"; fi
run "step 5: kubeconfig (CA from URL)" bash "$S/step5.sh"
run "step 6: verify (CA from URL)" bash "$S/step6.sh"
run "step 7: cluster Secret (CA from URL)" bash "$S/step7.sh" && cp "$SECRET" /out/work/secret-server.yaml

# --- variant 3: no CA (step 4C) ---------------------------------------------
export INSECURE=true
run "step 5: kubeconfig (INSECURE=true)" bash "$S/step5.sh"
if grep -q 'insecure-skip-tls-verify: true' "kubeconfig-${CLUSTER_NAME}-${SA_NAME}" \
   && ! grep -q 'certificate-authority-data' "kubeconfig-${CLUSTER_NAME}-${SA_NAME}"; then
  pass "insecure kubeconfig has no CA"
else fail "insecure kubeconfig has no CA"; fi
run "step 6: verify (INSECURE=true)" bash "$S/step6.sh"
if run "step 7: cluster Secret (INSECURE=true)" bash "$S/step7.sh"; then
  cp "$SECRET" /out/work/secret-insecure.yaml
  if grep -q '"insecure": true' "$SECRET" && ! grep -q '"caData"' "$SECRET"; then
    pass "insecure Secret has insecure=true and no caData"
  else fail "insecure Secret has insecure=true and no caData"; fi
fi
unset INSECURE

# --- a Role granting bitnami.com rights, like an app's sealed-secrets-modifier ------
# Kubernetes lets a token create a Role only with rights the token already holds. After
# the runbook's steps 1-3 (admin only) that Role must be refused; after the script's step
# 3b (every verb on bitnami.com) it must be accepted. Asked as the ServiceAccount, with a
# server-side dry run, so the API runs the real escalation check and creates nothing.
cat > /out/work/sealed-role.yaml <<'EOF'
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: sealed-secrets-modifier
  namespace: app-team-a
rules:
- apiGroups: ["bitnami.com"]
  resources: ["*"]
  verbs: ["get", "list", "watch", "create", "update", "patch", "delete"]
EOF
role_dry_run() {
  kubectl apply --dry-run=server -f /out/work/sealed-role.yaml \
    --as="system:serviceaccount:${SA_NS}:${SA_NAME}" 2>&1
}
echo; echo "--- Role granting bitnami.com rights, before step 3b"
out="$(role_dry_run)"; echo "$out"
if echo "$out" | grep -q 'not currently held'; then
  pass "with admin only, the token cannot create a Role granting bitnami.com rights (escalation check)"
else fail "with admin only, the Role granting bitnami.com rights should be refused"; fi

# --- make-argocd-kubeconfig.sh: the same team1 account, one run per CA mode ------
# The script re-applies steps 1-3 (no change: same ServiceAccount, same token) and
# writes the cluster Secret that run.sh then applies to argocd-hub-cluster. Argo CD
# keys a cluster by its API URL, so the script's Secrets and the manual ones are
# applied one at a time, never side by side. kind has no monitoring-edit ClusterRole,
# hence --extra-roles "".
script_mode() {   # name, script CA arguments...
  local mode="$1"; shift
  local dir="/out/script-${mode}" out rc secret
  mkdir -p "$dir" && cd "$dir" || return 1
  echo; echo "--- make-argocd-kubeconfig.sh -t ${TEAM} ($mode)"
  out="$(bash /out/work/make-argocd-kubeconfig.sh -t "$TEAM" -n app-team-a,app-team-b \
          -d "$ARGOCD_NS" -s "$API_URL" -c "$CLUSTER_NAME" --extra-roles "" "$@" 2>&1)"; rc=$?
  echo "$out" | tee "$dir/run.log"
  secret="argocd-cluster-${CLUSTER_NAME}-${TEAM}.yaml"
  if [ $rc -eq 0 ] && ! echo "$out" | grep -q '^   WARN ' && [ -s "$secret" ] \
     && grep -q "^  namespace: ${ARGOCD_NS}\$" "$secret"; then
    pass "script ($mode): steps 1-7, every check in step 6 ok, Secret for namespace ${ARGOCD_NS} (--destination)"
    cp "$secret" "/out/work/secret-script-${mode}.yaml"
  else
    fail "script ($mode) (rc=$rc)"; return 1
  fi
}

script_mode cafile --ca-file /out/work/kind-ca.crt && \
  if grep -q '"insecure": false' /out/work/secret-script-cafile.yaml && grep -q '"caData"' /out/work/secret-script-cafile.yaml; then
    pass "script Secret with --ca-file has insecure=false + caData"
  else fail "script Secret with --ca-file has insecure=false + caData"; fi

if grep -q 'ok    create sealedsecrets in app-team-a' /out/script-cafile/run.log; then
  pass "script step 6 checked SealedSecrets (CRD installed): create and delete allowed"
else fail "script step 6 checked SealedSecrets"; fi
echo; echo "--- Role granting bitnami.com rights, after step 3b"
out="$(role_dry_run)"; echo "$out"
if echo "$out" | grep -q 'created (server dry run)\|configured (server dry run)\|unchanged (server dry run)'; then
  pass "after step 3b, the token can create a Role granting bitnami.com rights"
else fail "after step 3b, the Role granting bitnami.com rights should be accepted"; fi

script_mode insecure --insecure && \
  if grep -q '"insecure": true' /out/work/secret-script-insecure.yaml && ! grep -q '"caData"' /out/work/secret-script-insecure.yaml; then
    pass "script Secret with --insecure has insecure=true and no caData"
  else fail "script Secret with --insecure has insecure=true and no caData"; fi

# kind's API sends only its server cert, so the default mode pins it and says so
script_mode server && \
  if grep -q 'WARNING: only the server cert was sent' /out/script-server/run.log && grep -q '"caData"' /out/work/secret-script-server.yaml; then
    pass "script default mode took the CA from the API URL (pinning warning shown, as kind sends no chain)"
  else fail "script default mode took the CA from the API URL"; fi

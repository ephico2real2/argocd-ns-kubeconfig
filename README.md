# Namespace-scoped kubeconfig for an external Argo CD (OpenShift as plain Kubernetes)

The step-by-step procedure lives in the runbook doc. This script runs the same
steps 1-7 in one go.

| Object | Where | Purpose |
|---|---|---|
| ServiceAccount `<team>-argocd-manager` | kube-system | Identity Argo CD uses |
| Secret `<team>-argocd-manager-token` (type `kubernetes.io/service-account-token`) | kube-system | Long-lived token (manually created, no expiry) |
| RoleBinding `<team>-argocd-manager-admin` -> ClusterRole `admin` | each target namespace | Admin in that namespace only |

```bash
oc login https://api.<cluster>.<domain>:6443        # cluster admin

# CA pulled from the API URL itself (default)
./make-argocd-kubeconfig.sh -t team1 -n app-team-a,app-team-b -s https://api.<cluster>.<domain>:6443

# CA from a file (corporate root + intermediates)
./make-argocd-kubeconfig.sh -t team1 -n app-team-a,app-team-b --ca-file ./ca.pem

# No CA
./make-argocd-kubeconfig.sh -t team1 -n app-team-a,app-team-b --insecure

# Print the manifests only
./make-argocd-kubeconfig.sh -t team1 -n app-team-a,app-team-b --render
```

Outputs (mode 600, both hold the non-expiring token):
- `kubeconfig-<cluster>-<team>-argocd-manager`
- `argocd-cluster-<cluster>-<team>.yaml`: the Argo CD cluster Secret, ready for the
  Argo CD team. Use `--argocd-namespace NS` if Argo CD does not run in `argocd`.

Setting `CA_FILE=/path/ca.pem` in the environment has the same effect as `--ca-file`.

Notes
- `--ca-from-server` keeps the certificates above the API's server cert. If the
  server does not send its root, the file holds intermediates only: it works, but
  add the corporate root before the intermediate rotates. Confirm the printed
  fingerprints with the PKI team.
- A kubeconfig can't carry both a CA and `insecure-skip-tls-verify`.
- Argo CD keys clusters by API URL: one cluster Secret per cluster per Argo CD instance.

## Testing on kind

`test/kind/run.sh` checks the whole setup end to end on two kind clusters:
`argocd-hub` runs Argo CD, and `target` stands in for the OpenShift cluster.
It extracts steps 1-7 from `RUNBOOK.md` and runs them as written, so a change
to the runbook is tested too.

| Check | Expected |
|---|---|
| Runbook steps 1-7 (CA file, CA from URL, insecure) | each step succeeds; step 6 prints only `ok` |
| Argo CD Application into `app-team-a` | Synced; Deployment and Service on the target |
| Application into `other-ns` (not in `namespaces`, no RoleBinding) | never Synced; nothing created |
| Cluster Secret with a wrong `caData` | Argo CD cannot reach the cluster |
| Cluster Secret variants: CA file, CA from URL, insecure | Argo CD heals a deleted Service through each |
| One-shot `make-argocd-kubeconfig.sh` | completes with no warnings |

Run it on a Mac with colima or Docker Desktop, or on Linux:

```bash
brew install kind kubectl          # if missing
colima start --cpu 4 --memory 8    # or Docker Desktop
./test/kind/run.sh                 # about 10 minutes
KEEP=1 ./test/kind/run.sh          # keep the clusters to look around
ARGOCD_VERSION=v3.1.0 ./test/kind/run.sh
```

The same test runs in GitHub Actions (`.github/workflows/kind-e2e.yml`), on
push to these files or by hand from the Actions tab. It uploads the report and
logs only, never the tokens.

What kind cannot test: SCCs, Routes, the custom API certificate chain, and
OpenShift's token-Secret behaviour across upgrades. kind's API server sends
only its server certificate, so step 4A takes its pinning path; on OpenShift
it keeps whatever intermediates the API sends. The test uses the target's node IP as the API
URL because kind's certificate covers it; on OpenShift always use the API hostname.

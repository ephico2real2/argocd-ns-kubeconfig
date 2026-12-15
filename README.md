# Namespace-scoped access for an external Argo CD on OpenShift

An open-source Argo CD outside our OpenShift cluster manages apps in it as if it were plain Kubernetes. This repo
gives that Argo CD one ServiceAccount token with `admin` in the namespaces we choose, and nothing else: no
cluster-admin, no ClusterRoleBinding, nothing of Argo CD installed on our cluster.

| What | Use it to |
|---|---|
| [`make-argocd-kubeconfig.sh`](make-argocd-kubeconfig.sh) | do everything in one command: the ServiceAccount, token, RoleBindings, CA, kubeconfig, checks and the Argo CD cluster Secret (this page) |
| [`clusterrole-make-argocd-kubeconfig.sh`](clusterrole-make-argocd-kubeconfig.sh) | the same script, binding ClusterRole `cluster-admin` by RoleBinding in each namespace instead of `admin` + read-all: every verb on every namespaced type in those namespaces only, nothing cluster-scoped; pods there may use any SCC |
| [`manual-runbook.md`](manual-runbook.md) ([`.html`](manual-runbook.html)) | do the same steps by hand, one command at a time; also the Argo CD side, OpenShift gotchas and troubleshooting |
| [`docs/SEALED-SECRETS-CHEATSHEET.md`](docs/SEALED-SECRETS-CHEATSHEET.md) | go from a Sealed Secrets install to the first SealedSecret deployed by Argo CD: certificate, sealing, checks, key backup |
| [`docs/REFERENCE-ARCHITECTURE.md`](docs/REFERENCE-ARCHITECTURE.md) | see how the two clusters relate, where Argo CD runs and how it deploys into the other cluster |
| [`argocd-manager-rbac.yaml`](argocd-manager-rbac.yaml) | read or apply the objects the script creates (example team `team1`) |
| `apps/hello-world/` | deploy a sample app that fits OpenShift's `restricted-v2` SCC |
| `test/kind/` | test all of it on two kind clusters, locally or in CI |

## make-argocd-kubeconfig.sh

### What it does

Run as a cluster admin, it goes through seven steps and prints each one:

| Step | What happens | Changes the cluster? |
|---|---|---|
| 1 | ServiceAccount `<team>-argocd-manager` in `kube-system` | yes |
| 2 | token Secret `<team>-argocd-manager-token`, type `kubernetes.io/service-account-token`: the token never expires and is revoked by deleting the Secret | yes |
| 3 | RoleBinding `<team>-argocd-manager-admin` to ClusterRole `admin` in each namespace you list | yes |
| 3b | ClusterRole `<team>-argocd-manager-read-all` (get, list, watch on every type) and ClusterRole `<team>-argocd-manager-sealed-secrets` (every verb on `bitnami.com`), each bound in each namespace, plus a RoleBinding for each `--extra-roles` ClusterRole (default `monitoring-edit`) | yes |
| 4 | the CA for the API's certificate: pulled from the API URL, read from a file, or skipped | no |
| 5 | the kubeconfig: token plus CA (or `insecure-skip-tls-verify`) | no |
| 6 | checks the kubeconfig: TLS, identity, allowed and denied actions | no |
| 7 | the Argo CD cluster Secret, filled in, for the `--destination` namespace on the Argo CD cluster | no |

Steps 1-3 use `oc apply`, so running the script again is safe: it changes nothing that is already right, and the
token stays the same.

Why step 3b: Argo CD lists every resource type in each namespace it manages, and stops the whole cluster at the first
it cannot list ("failed to load initial state of resource ... is forbidden ... cannot list"). On OpenShift, `admin`
does not cover operator types such as `monitoring.coreos.com` or `metal3.io`. The read-all ClusterRole lets the token
read every type, but only in the namespaces where it is bound; it adds no writes and nothing cluster-scoped.
`monitoring-edit` lets apps ship ServiceMonitors, PodMonitors and PrometheusRules. The sealed-secrets role lets Argo CD
apply SealedSecrets, and app Roles that grant `bitnami.com` rights: Kubernetes only lets a token grant what it holds,
so a Role with `resources: ["*"]` on `bitnami.com` needs the token to hold `*` there too. Do not widen the read-all verbs to
`*`: on OpenShift that includes `use` on every SCC, so the token could run privileged pods.

### Before you run it

- `oc login` to the cluster as a cluster admin. The script uses your current context, and its API URL unless you
  pass `-s`.
- The target namespaces exist. The script stops if one is missing; Argo CD cannot create namespaces in this design.
- `oc`, `base64`, and `openssl` (for the CA-from-URL mode) on your workstation. To use `kubectl`, set `KUBECTL=kubectl`.
- The API URL is the hostname on the API's certificate, `https://api.<cluster>.<domain>:6443`, never an IP or `api-int`.
- The namespace Argo CD runs in on its own cluster, for `--destination`. Ask the Argo CD team; it is not always
  `argocd`, and the script has no default for it.

### Run it

Two clusters, two logins. The script runs against the first cluster and writes two files; one of them, the cluster
Secret, is applied to the second.

| | Which cluster | In the kind test |
|---|---|---|
| first | the cluster Argo CD deploys **into**: our OpenShift cluster | `deploy-hub-cluster` |
| second | the cluster where Argo CD **runs** | `argocd-hub-cluster` |

**1. Log in to the first cluster and run the script**

```bash
oc login https://api.<cluster>.<domain>:6443        # the OpenShift cluster, as a cluster admin

./make-argocd-kubeconfig.sh \
  --team team1 \
  --namespaces app-team-a,app-team-b \
  --destination argocd \
  --server https://api.<cluster>.<domain>:6443 \
  --ca-file ./ca.pem
```

`--destination` is the namespace Argo CD runs in on the second cluster. It is used in one place only: the
`metadata.namespace` of the cluster Secret, the object Argo CD reads to connect to the remote cluster. The kubeconfig
does not use it (its context namespace is the first namespace from `--namespaces`, a default for `oc` commands). Use
the name the Argo CD team gives you: the script refuses to run without it rather than guess `argocd`.

The script writes two files, both mode 600, both holding a token that never expires:

| File | Where it goes |
|---|---|
| `kubeconfig-<cluster>-team1-argocd-manager` | stays with you, to test access: `oc --kubeconfig kubeconfig-<cluster>-team1-argocd-manager get pods -n app-team-a` |
| `argocd-cluster-<cluster>-team1.yaml` | to the second cluster: the Argo CD cluster Secret, already set to the `--destination` namespace |

**2. Log in to the second cluster and apply the Secret**

```bash
oc login https://api.<argocd-cluster>.<domain>:6443    # or: oc config use-context <argocd-cluster>
oc apply -f argocd-cluster-<cluster>-team1.yaml          # lands in the --destination namespace
oc -n argocd get secret cluster-<cluster>-team1 \
  -L argocd.argoproj.io/secret-type                      # use your --destination namespace in -n
```

No access to the second cluster? Send the file to its owners over a secure channel and they apply it. The script
works on your current context, so log back in to the first cluster before running it again.

**With `caData`, or without**

The CA option decides what the Secret's `tlsClientConfig` holds:

```bash
# with caData, from the corporate root CA (+ intermediates) as a PEM file: recommended
./make-argocd-kubeconfig.sh -t team1 -n app-team-a,app-team-b -d argocd \
  -s https://api.<cluster>.<domain>:6443 --ca-file ./ca.pem

# with caData, from the chain the API sends (the default): confirm the fingerprints it prints with the PKI team
./make-argocd-kubeconfig.sh -t team1 -n app-team-a,app-team-b -d argocd \
  -s https://api.<cluster>.<domain>:6443

# without caData: TLS is not verified
./make-argocd-kubeconfig.sh -t team1 -n app-team-a,app-team-b -d argocd \
  -s https://api.<cluster>.<domain>:6443 --insecure
```

| Run with | `tlsClientConfig` in the cluster Secret | Argo CD |
|---|---|---|
| `--ca-file ca.pem` | `"insecure": false` and `"caData"`: the PEM file | checks the API's certificate against our CA |
| no CA option | `"insecure": false` and `"caData"`: the chain the API sent | checks the certificate against that chain |
| `--insecure` | `"insecure": true`, no `caData` | does not check the certificate |

`manual-runbook.md` step 4B shows where to get `ca.pem`: from the PKI team, or from the cluster's `user-ca-bundle`
ConfigMap in `openshift-config`. All three modes are tested on kind: `test/kind/run.sh` runs the script against
`deploy-hub-cluster` with `--destination argocd`, applies each Secret to `argocd-hub-cluster` in turn, and checks
that Argo CD can still sync through it ([docs/REFERENCE-ARCHITECTURE.md](docs/REFERENCE-ARCHITECTURE.md)).

### Check the output

Step 6 prints one line per check. Every line must say `ok`:

```text
== Step 6: verify
>> TLS + token OK
>> Authenticated as: system:serviceaccount:kube-system:team1-argocd-manager
   ok    create deployments.apps in app-team-a         -> yes
   ok    delete secrets in app-team-a                  -> yes
   ok    list podtemplates in app-team-a               -> yes
   ok    create sealedsecrets in app-team-a            -> yes
   ok    delete sealedsecrets in app-team-a            -> yes
   ok    create podmonitors in app-team-a              -> yes
   ok    create deployments.apps in app-team-b         -> yes
   ok    delete secrets in app-team-b                  -> yes
   ok    list podtemplates in app-team-b               -> yes
   ok    create sealedsecrets in app-team-b            -> yes
   ok    delete sealedsecrets in app-team-b            -> yes
   ok    create podmonitors in app-team-b              -> yes
   ok    list pods in all namespaces                   -> no
   ok    create clusterroles (cluster-scope)           -> no
   ok    create namespaces                             -> no
```

A `WARN` line means the token can do more, or less, than intended. The script still finishes, so stop there and fix
the RoleBindings before handing anything over. A TLS error in step 6 ends the script with the `openssl s_client`
command that shows who issued the API's certificate.

In the CA-from-URL mode, step 4 also prints what the API sent. "Root CA included" is the good case. "NOTE: the
server did not send its root" means the file holds only intermediates: it works until the intermediate is replaced,
so prefer `--ca-file` with the root. "WARNING: only the server cert was sent" means the kubeconfig pins the server
certificate and breaks when it is renewed.

### Hand-off to the Argo CD team

Whether you applied the cluster Secret yourself (step 2) or sent it to them, the Argo CD team needs two settings of
their own, both in `manual-runbook.md` under **Argo CD side**:

- `resource.respectRBAC: "normal"` in `argocd-cm`, so Argo CD skips resource types the token cannot list;
- an AppProject whose `destinations` are the same namespaces, with `clusterResourceWhitelist: []`.

### Options

| Option | Default | Meaning |
|---|---|---|
| `-t`, `--team NAME` | required | team name; the ServiceAccount becomes `<team>-argocd-manager` (lowercase, digits, `-`) |
| `-n`, `--namespaces LIST` | required | comma-separated namespaces Argo CD may manage |
| `-d`, `--destination NS` | required | the namespace Argo CD runs in, on the second cluster: the cluster Secret's `metadata.namespace`, and nothing else (`--argocd-namespace` still works) |
| `-s`, `--server URL` | current context | the API URL |
| `--ca-from-server` | yes | pull the CA chain from the API URL |
| `--ca-file FILE` | | use this PEM file (root + intermediates) |
| `--insecure` | | no CA; `insecure-skip-tls-verify: true` and `"insecure": true` |
| `-c`, `--cluster-name NAME` | from the API host | the cluster name in the kubeconfig and the Secret |
| `-o`, `--out FILE` | `kubeconfig-<cluster>-<team>-argocd-manager` | the kubeconfig path |
| `--sa-namespace NS` | `kube-system` | where the ServiceAccount lives |
| `--role CLUSTERROLE` | `admin` | the ClusterRole bound in each namespace |
| `--extra-roles LIST` | `monitoring-edit` | more ClusterRoles bound in each namespace, comma-separated, as `<team>-argocd-manager-<role>`; `""` for none. The script stops if one does not exist |
| `--no-read-all` | | skip step 3b's read-all ClusterRole and its RoleBindings |
| `--no-sealed-secrets` | | skip step 3b's sealed-secrets ClusterRole (every verb on `bitnami.com`) and its RoleBindings |
| `--render` | | print the manifests for steps 1-3 and change nothing |
| `--skip-apply` | | steps 1-3 are already applied; run steps 4-7 only |

Each option can also come from the environment: `TEAM`, `NAMESPACES`, `API_SERVER`, `CLUSTER_NAME`, `CA_FILE`,
`OUT`, `DESTINATION` (or `ARGOCD_NS`), `SA_NAMESPACE`, `ROLE`, `EXTRA_ROLES`, `READ_ALL` and `SEALED_SECRETS` (`yes` or `no`), and `KUBECTL`.

### When someone else applies the objects

Where a change goes through review or GitOps, split the run in two:

```bash
# 1. print the manifests for review; nothing is changed
./make-argocd-kubeconfig.sh -t team1 -n app-team-a,app-team-b --render > team1-argocd-manager.yaml

# 2. once they are applied, build the kubeconfig and the cluster Secret from what is on the cluster
./make-argocd-kubeconfig.sh -t team1 -n app-team-a,app-team-b -d argocd --skip-apply --ca-file ./ca.pem
```

### Day two

| Task | With the script |
|---|---|
| Add a namespace | create it, then run the script again with the full list (`-n app-team-a,app-team-b,app-team-c`). The token does not change; send the new cluster Secret, and have the Argo CD team add the namespace to the AppProject |
| Remove a namespace | the Argo CD team removes it from the cluster Secret and the AppProject first; then `oc -n <ns> delete rolebinding -l argocd-external/team=<team>` (the `-admin`, `-read-all`, `-sealed-secrets` and extra-role bindings), and leave it out of `-n` from then on |
| Rotate the token | `oc -n kube-system delete secret <team>-argocd-manager-token`, then run the script again: step 2 recreates the Secret with a new token. The old token stops working at once, so send the new cluster Secret straight away |
| Update the CA | run with `--skip-apply` and the new `--ca-file`, and send the new cluster Secret |
| After an OpenShift upgrade | run with `--skip-apply`: step 6 shows the token still works |
| Revoke all access | `./make-argocd-kubeconfig.sh -t <team> -n <list> --render \| oc delete -f -`; the Argo CD team deletes the cluster Secret |

### Limits

- Argo CD keys a cluster by its API URL, so one Argo CD instance holds one cluster Secret per cluster. A second team on
  the same cluster and the same Argo CD shares the first team's account (add its namespaces to `-n`), or gets its own
  Argo CD instance.
- SCCs, Routes and the token Secret across OpenShift upgrades are in `manual-runbook.md`, under **OpenShift-specific
  gotchas**.

## Sample app: hello-world

`apps/hello-world/base` is a small nginx (non-root, port 8080, all capabilities
dropped) that answers "Hello, world from Argo CD". It fits OpenShift's
`restricted-v2` SCC. `apps/hello-world/overlays/openshift` adds an edge Route;
uncomment its `images:` entry to pull from the on-prem registry mirror.

## Testing on kind

Two kind clusters, from `clusters/kind/`:

| Cluster | Role |
|---|---|
| `argocd-hub-cluster` | runs Argo CD, standing in for the external Argo CD |
| `deploy-hub-cluster` | stands in for OpenShift: `app-team-a`, `app-team-b` (managed) and `other-ns` (not managed) |

`test/kind/run.sh` runs in stages; `all` runs them in order and deletes the clusters.

| Stage | What it checks |
|---|---|
| `up` | both clusters and the target namespaces; the sealed-secrets controller (`SEALED_SECRETS_VERSION`, default `v0.39.1`) in `deploy-hub-cluster` |
| `argocd` | Argo CD with `resource.respectRBAC: normal`, plus a repository credential when `GIT_TOKEN` is set |
| `onboard` | against `deploy-hub-cluster`: `manual-runbook.md` steps 1-7 as written (CA file, CA from the API URL, `INSECURE=true`), then `make-argocd-kubeconfig.sh` as `team1` in each CA mode (`--ca-file`, `--insecure`, default). A Role granting every `bitnami.com` type is refused with `admin` only and accepted after the script's step 3b (server-side dry run as the ServiceAccount) |
| `deploy` | the script's cluster Secret, with `caData`, applied to `argocd-hub-cluster`; hello-world synced into `app-team-a`, Healthy, and answering on its Service; an app aimed at `other-ns` never syncs and creates nothing; Argo CD applies `apps/sealed-secrets-probe` (that Role, and a SealedSecret sealed at run time with `kubeseal`) and the controller unseals it to the sealed value |
| `tls` | a wrong `caData` is rejected; then each cluster Secret in turn lets Argo CD heal a deleted Service: the script's without `caData` and with the CA from the URL, the runbook's three, and the script's with `caData` again |

Argo CD pulls hello-world from this repo at the current commit, so push app
changes before testing them. The repo is private, so give it a read token.

Run it on a Mac with colima or Docker Desktop, or on Linux:

```bash
brew install kind kubectl gh       # if missing
colima start --cpu 4 --memory 8    # or Docker Desktop
GIT_TOKEN=$(gh auth token) ./test/kind/run.sh          # all stages, about 10 minutes
GIT_TOKEN=$(gh auth token) KEEP=1 ./test/kind/run.sh   # keep the clusters to look around
./test/kind/run.sh down                                # delete them later
```

In GitHub Actions, `.github/workflows/argocd-two-clusters.yaml` runs one step
per stage on every push to these files, or by hand from the Actions tab with an
Argo CD version. `kind-e2e.yml` runs `all` in one step, by hand only. Both
upload the report and logs, never the tokens.

What kind cannot test: SCCs, Routes, the custom API certificate chain, and
OpenShift's token-Secret behaviour across upgrades. kind's API server sends
only its server certificate, so step 4A takes its pinning path; on OpenShift
it keeps whatever intermediates the API sends. The test uses the target's node
IP as the API URL because kind's certificate covers it; on OpenShift always
use the API hostname.

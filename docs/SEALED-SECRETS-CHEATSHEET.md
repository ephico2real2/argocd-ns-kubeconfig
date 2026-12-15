# Sealed Secrets cheat sheet: from install to the first SealedSecret deployed by Argo CD

For a cluster onboarded with [`make-argocd-kubeconfig.sh`](../make-argocd-kubeconfig.sh), whose step 3b gives
the Argo CD token every verb on `bitnami.com` in the target namespaces. The examples use these values; set them
for your cluster first:

```sh
SS_NS=sealed-secrets                   # namespace the controller runs in (controller.yaml installs use kube-system)
SS_NAME=sealed-secrets-controller      # controller Service name; Helm installs often name it sealed-secrets
NS=app-team-a                          # namespace the app (and its secret) lives in
```

## 1. Find the controller

The name and namespace depend on how it was installed:

```sh
oc get deploy -A | grep -i sealed
oc get crd sealedsecrets.bitnami.com
```

Set `SS_NS` and `SS_NAME` from what this shows. `kubeseal --fetch-cert` talks to the controller's **Service**,
so check its name too:

```sh
oc -n "$SS_NS" get svc
```

## 2. Get `kubeseal` onto the jump host

Bring the binary in through your usual approved route, at the same version as the controller (on-prem clusters
have no direct internet access). Check:

```sh
kubeseal --version
oc -n "$SS_NS" get deploy "$SS_NAME" -o jsonpath='{.spec.template.spec.containers[0].image}{"\n"}'
```

## 3. Publish the public certificate

App teams use it to seal secrets offline, without access to the cluster:

```sh
kubeseal --controller-namespace "$SS_NS" --controller-name "$SS_NAME" \
  --fetch-cert > sealed-secrets-cert.pem
```

Put it in a shared Git repo, one file per cluster. It is a public key, so that is safe.

## 4. Seal a secret (the app team's workflow)

```sh
oc create secret generic db-creds -n "$NS" \
  --from-literal=password='S3cret!' --dry-run=client -o yaml \
| kubeseal --cert sealed-secrets-cert.pem -o yaml > db-creds-sealed.yaml
```

Commit only `db-creds-sealed.yaml`, never the plain Secret. By default it is locked to that name and namespace,
so it will not unseal anywhere else.

## 5. Let Argo CD apply it

Push it with the app's manifests and let Argo CD sync. Then check:

```sh
oc -n "$NS" get sealedsecret db-creds   # status should show Synced
oc -n "$NS" get secret db-creds         # created by the controller, not by Argo CD
```

If the sync fails with `forbidden` on `sealedsecrets.bitnami.com`, the token lacks step 3b. Rerun
`make-argocd-kubeconfig.sh` (without `--no-sealed-secrets`), or check:

```sh
oc auth can-i create sealedsecrets.bitnami.com -n "$NS" \
  --as=system:serviceaccount:kube-system:<team>-argocd-manager
```

The same rights let Argo CD apply app Roles that grant `bitnami.com` rights. Kubernetes only lets a token create
a Role with rights it holds itself.

## 6. Back up the private key now

If the cluster is rebuilt and this key is lost, every SealedSecret in Git becomes unreadable:

```sh
oc -n "$SS_NS" get secret -l sealedsecrets.bitnami.com/sealed-secrets-key -o yaml > sealed-secrets-keys.yaml
```

This file holds private keys. Store it somewhere protected, never in Git (`.gitignore` here lists it). Back it up
again after each key renewal, which happens every 30 days by default. Old keys are kept, so existing
SealedSecrets keep working.

## Habits to set with app teams

- **Seal per cluster.** Each cluster has its own key, so the same namespace on two clusters needs two
  SealedSecrets, each sealed with that cluster's certificate.
- **Fetch a fresh certificate now and then.** After a renewal the controller seals with the new key; secrets
  sealed with older keys still decrypt.
- **Rotating a value means resealing and committing.** The controller updates the Secret.

## Tested

The kind CI (`test/kind/run.sh`, `onboard` and `deploy` stages) installs the controller on
`deploy-hub-cluster` and checks the path above end to end: the token is refused a `bitnami.com` Role with `admin`
only and accepted after step 3b, then Argo CD applies a SealedSecret sealed at run time with `kubeseal`, and the
controller unseals it to the sealed value.

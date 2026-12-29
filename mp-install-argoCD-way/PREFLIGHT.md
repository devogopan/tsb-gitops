# Preflight

Cluster: `in-cluster` (this is the MP cluster, CP will be on the same cluster)

Needs `SETUP.md` done first (kind, Postgres, ES, Argo CD, registry, Vault).
Everything here is installed by Argo CD from Git, so commit and push before each apply.
The Management Plane is not part of this. It is a separate, manual step (`install/INSTALL-MP.md`).

## 1. Fill in the addresses

Vault address (from `SETUP.md` section 5):

```bash
docker inspect -f '{{ .NetworkSettings.Networks.kind.IPAddress }}' vault-lab
```

Replace `REPLACE_VAULT_IP` with it in:

- `preflight/prereqs/eso-store/clustersecretstore.yaml`
- `preflight/prereqs/pki/clusterissuers.yaml` (two places)
- `preflight/check/config.yaml` (`VAULT_ADDR`)

Registry address (`SETUP.md` section 4) goes in:

- `preflight/image-sync/config.yaml` (`TARGET_REGISTRY`)
- `preflight/check/config.yaml` (`REGISTRY_URL`)

## 2. Apply

```bash
kubectl -n argocd apply -f argocd-config/appproject-tsb.yaml
kubectl -n argocd apply -f mp-install-argoCD-way/preflight/prereqs/appproject.yaml
kubectl -n argocd apply -f mp-install-argoCD-way/root-application.yaml
```

`prereqs-root` holds the child Applications of `preflight/prereqs/apps/`.
Argo CD syncs them in waves and waits for each wave to be Healthy:

| Wave | Application | Namespace | What |
|---|---|---|---|
| 0 | `cert-manager` | `cert-manager` | cert-manager (remove the file if the customer has its own) |
| 0 | `external-secrets` | `external-secrets` | ESO and the Vault `vault-backend` store |
| 1 | `pki` | `cert-manager` | ClusterIssuers `vault-tsb-certs` (Y) and `vault-istio-ca` (X) |
| 2 | `prereqs-image-sync` | `image-sync` | TSB images to the local registry (1.14.3005 and 1.14.3020). Copies a version only if some of its images are missing, and saves the image lists |
| 2 | `mp-secrets` | `tsb` | the three Secrets of the MP (admin, postgres, elastic), made by ESO from Vault |
| 3 | `mp-preflight` | `mp-preflight` | the single check of everything above |

The root stops here. When the check passes the root is Healthy.

Watch it:

```bash
argocd app list
kubectl get clustersecretstore vault-backend      # READY True
kubectl get clusterissuer                         # both READY True
kubectl -n tsb get externalsecret,secret          # the three MP Secrets
```

If a wave fails, the next ones do not start. Fix it and sync `prereqs-root` again:

```bash
argocd app sync prereqs-root
```

## 3. The check

One Job, `mp-preflight`, in namespace `mp-preflight`. It does two things:

- Rules: cert-manager version and feature gate, ESO version, Postgres and ES versions, Postgres CREATE privilege, Vault state.
- Live tests: the node pulls an image, X and Y are present in Vault (X with `pathlen:1`), a test certificate from cert-manager
  and from both ClusterIssuers (the chain is verified against the public certificate of Y and X), the ClusterSecretStore is Ready,
  the three MP ExternalSecrets are synced, a write to Postgres and to ES.

Every image that image-sync listed (all versions) is looked up in the registry, so nobody needs to type an image list.

```bash
kubectl -n mp-preflight logs job/mp-preflight -c check
kubectl -n mp-preflight get cm mp-preflight-<RUN_ID> -o yaml | grep mp-preflight
kubectl -n image-sync logs job/image-sync
```

A FAIL fails the Job and the sync. A WARN does not.

To run again, change `RUN_ID` in `preflight/check/config.yaml`, commit and push.

All checks must be PASS before the MP install.

### What the check can and cannot do

It never reads a Secret, never gets a Vault token and never asks for a service account token.

- ClusterIssuer Ready means cert-manager itself logged in to Vault. ClusterSecretStore Ready means ESO did.
- It reads only the status of ExternalSecrets, Issuers and Certificates, and the public certificate of a CertificateRequest.
- The MP Secrets are checked by status (Ready, synced). Their content is tested offline by `install/test.sh`
  (the ExternalSecret templates must give the same Secrets as the chart, with fake values), and used for real when the MP starts.

### Credentials in these namespaces

The Postgres and ES logins of the check and the Tetrate credentials of image-sync exist only while the Job runs.
Their ExternalSecrets are sync hooks. The Job deletes them at the end (also after a failure), and ESO deletes the Secret with them.
Between runs there is no credential in `mp-preflight` or `image-sync`.

The `vault-backend` store can be used only from the namespaces `tsb`, `mp-preflight`, `image-sync`, and, for the CP (`../cp-install-argoCD-way/PREFLIGHT-CP.md`), `cp-preflight` and `istio-system`.

The Applications and the namespaces stay, because the check is used again after the MP install, after a rotation and for the upgrade.
The result ConfigMaps (`mp-preflight-<RUN_ID>`, `image-sync-<RUN_ID>`) and the image lists contain no secrets. Keep them as the record.
At the customer, when the preflight is no longer wanted: remove its Applications from `preflight/prereqs/apps/` in Git, delete them in Argo CD, then delete the namespaces `mp-preflight` and `image-sync`.
Never delete `cert-manager`, `external-secrets` or the issuers: the MP and the rotation depend on them.

## 4. Start again from a clean state

Keeps kind, Postgres, ES, Argo CD, Vault and the registry. The images stay in the registry, so image-sync skips the copy.
If the CP is installed, remove it first (`../cp-install-argoCD-way/PREFLIGHT-CP.md`, section 4).
If the MP is installed, it is not part of this. Remove it first (`install/INSTALL-MP.md`, section 8), and the postflight Application (`argocd app delete mp-postflight --cascade`, then `kubectl delete ns mp-postflight`).

Delete the ExternalSecrets first. They have a finalizer that only the ESO controller can remove.
If the ESO namespace goes first, the namespace hangs in Terminating (`externalsecrets.external-secrets.io/externalsecret-cleanup`).

```bash
# 1. stop the root, then remove the children with what they installed
argocd app delete prereqs-root -y
kubectl delete externalsecret --all -A --ignore-not-found
for a in mp-preflight mp-secrets prereqs-image-sync pki external-secrets cert-manager; do
  argocd app delete $a --cascade -y
done

# 2. namespaces and cluster-scoped objects
kubectl delete ns mp-preflight image-sync cert-manager external-secrets --ignore-not-found
kubectl delete clusterrole,clusterrolebinding mp-preflight-check --ignore-not-found
kubectl delete clusterissuer,clustersecretstore --all --ignore-not-found

# 3. webhooks (they point to services that no longer exist and block new objects)
kubectl get validatingwebhookconfiguration,mutatingwebhookconfiguration -o name | grep -E 'cert-manager|external-secrets' | xargs -r kubectl delete

# 4. CRDs
kubectl get crd -o name | grep -E 'cert-manager|external-secrets' | xargs -r kubectl delete
```

`mp-secrets` made the `tsb` namespace. Delete it only if the MP is not installed: `kubectl delete ns tsb`.

On macOS `xargs -r` is not available. Use `xargs kubectl delete` (it prints an error if the list is empty, ignore it).

If a namespace stays in Terminating, see what holds it:

```bash
kubectl get ns mp-preflight -o jsonpath='{.status.conditions[*].message}'
```

For the ExternalSecret finalizer, when the ESO controller is already gone, remove it by hand:

```bash
kubectl get externalsecret -A -o name | xargs -I{} kubectl patch {} --type merge -p '{"metadata":{"finalizers":null}}'
```

Check that nothing is left:

```bash
argocd app list
kubectl get ns | grep -E 'preflight|image-sync|cert-manager|external-secrets'
kubectl get crd | grep -E 'cert-manager|external-secrets'
kubectl get validatingwebhookconfiguration,mutatingwebhookconfiguration | grep -E 'cert-manager|external-secrets'
```

Then do section 2 again.

### Cleaning up the earlier names

Before the namespaces were renamed, the same objects were called `preflight` (namespace), `postflight` (namespace),
`mp-install-root`, `mp-install-check` and `mp-install-image-sync` (Applications), `preflight-check` and `preflight-image-sync` (ClusterRole and Role names).
If your cluster still has them, remove them the same way, before section 2:

```bash
argocd app delete mp-install-root mp-install-check mp-install-image-sync -y 2>/dev/null
kubectl delete externalsecret --all -A --ignore-not-found
kubectl delete ns preflight postflight --ignore-not-found
kubectl delete clusterrole,clusterrolebinding preflight-check preflight-image-sync --ignore-not-found
```

`mp-postflight` stays an Application name. Its namespace is now `mp-postflight` (delete the old one as above, then apply the postflight again).

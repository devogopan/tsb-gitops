# Preflight

Cluster: `in-cluster` (this is the MP cluster, CP will be on the same cluster)

Needs `SETUP.md` done first (kind, Postgres, ES, Argo CD, registry, Vault).
Everything here is installed by Argo CD from Git, so commit and push before each apply.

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
kubectl -n argocd apply -f mp-install-argoCD-way/preflight/prereqs/appproject.yaml
kubectl -n argocd apply -f mp-install-argoCD-way/root-application.yaml
```

`mp-install-root` holds the child Applications of `preflight/prereqs/apps/` and `install/argocd/apps/`. Without `install/` rendered and pushed, stop after wave 3 (see `install/INSTALL-MP.md`).
Argo CD syncs them in waves and waits for each wave to be Healthy:

| Wave | Application | What |
|---|---|---|
| 0 | `cert-manager` | cert-manager (remove the file if the customer has its own) |
| 0 | `external-secrets` | ESO and the Vault `vault-backend` store |
| 1 | `pki` | ClusterIssuers `vault-tsb-certs` (Y) and `vault-istio-ca` (X) |
| 2 | `image-sync` | TSB images to the local registry (1.14.3005 and 1.14.3020). Copies a version only if some of its images are missing, and saves the image lists |
| 3 | `mp-install-check` | the single check of everything above |

Watch it:

```bash
argocd app list
kubectl get clustersecretstore vault-backend      # READY True
kubectl get clusterissuer                         # both READY True
```

If a wave fails, the next ones do not start. Fix it and sync `mp-install-root` again:

```bash
argocd app sync mp-install-root
```

## 3. The check

One Job, `mp-install-check`, in namespace `preflight`. It does two things:

- Rules: cert-manager version and feature gate, ESO version, Postgres and ES versions, Postgres CREATE privilege, Vault state.
- Live tests: the node pulls an image, Vault login for cert-manager and ESO, a signed certificate, X with `pathlen:1`,
  a test certificate from cert-manager and from both ClusterIssuers, the ESO secrets arrive, a write to Postgres and to ES.

Every image that image-sync listed (all versions) is looked up in the registry, so nobody needs to type an image list.

```bash
kubectl -n preflight logs job/mp-install-check -c check
kubectl -n preflight get cm preflight-<RUN_ID> -o yaml | grep mp-install-check
```

A FAIL fails the Job and the sync. A WARN does not.

To run again, change `RUN_ID` in `preflight/check/config.yaml`, commit and push.

All checks must be PASS before the MP install.

## 4. Start again from a clean state

Keeps kind, Postgres, ES, Argo CD, Vault and the registry. The images stay in the registry, so image-sync skips the copy.

Delete the ExternalSecrets first. They have a finalizer that only the ESO controller can remove.
If the ESO namespace goes first, the namespace hangs in Terminating (`externalsecrets.external-secrets.io/externalsecret-cleanup`).

```bash
# 1. stop the root, then remove the children with what they installed
argocd app delete mp-install-root -y
kubectl delete externalsecret --all -A --ignore-not-found
for a in mp-install-check mp-install-image-sync pki external-secrets cert-manager; do
  argocd app delete $a --cascade -y
done

# 2. namespaces and cluster-scoped objects
kubectl delete ns preflight preflight-verify cert-manager external-secrets --ignore-not-found
kubectl delete clusterrole,clusterrolebinding preflight-check preflight-image-sync preflight-verify preflight-mp-install --ignore-not-found
kubectl delete clusterissuer,clustersecretstore --all --ignore-not-found

# 3. webhooks (they point to services that no longer exist and block new objects)
kubectl get validatingwebhookconfiguration,mutatingwebhookconfiguration -o name | grep -E 'cert-manager|external-secrets' | xargs -r kubectl delete

# 4. CRDs
kubectl get crd -o name | grep -E 'cert-manager|external-secrets' | xargs -r kubectl delete
```

On macOS `xargs -r` is not available. Use `xargs kubectl delete` (it prints an error if the list is empty, ignore it).

If a namespace stays in Terminating, see what holds it:

```bash
kubectl get ns preflight -o jsonpath='{.status.conditions[*].message}'
```

For the ExternalSecret finalizer, when the ESO controller is already gone, remove it by hand:

```bash
kubectl get externalsecret -A -o name | xargs -I{} kubectl patch {} --type merge -p '{"metadata":{"finalizers":null}}'
```

Check that nothing is left:

```bash
argocd app list
kubectl get ns | grep -E 'preflight|cert-manager|external-secrets'
kubectl get crd | grep -E 'cert-manager|external-secrets'
kubectl get validatingwebhookconfiguration,mutatingwebhookconfiguration | grep -E 'cert-manager|external-secrets'
```

Then do section 2 again (the AppProject for `tsb` as well, from `SETUP.md` section 3: `kubectl -n argocd apply -f argocd-config/appproject-tsb.yaml`).

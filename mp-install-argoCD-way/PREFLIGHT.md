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
kubectl -n argocd apply -f mp-install-argoCD-way/preflight/prereqs/root-application.yaml
```

`prereqs-root` holds the child Applications in `preflight/prereqs/apps/`.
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

If a wave fails, the next ones do not start. Fix it and sync `prereqs-root` again:

```bash
argocd app sync prereqs-root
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

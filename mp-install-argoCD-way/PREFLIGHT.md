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
- `preflight/clusters/in-cluster/config.yaml` (`VAULT_ADDR`)
- `preflight/verify/config.yaml` (`VAULT_ADDR`)

Registry address (`SETUP.md` section 4) goes in:

- `preflight/image-sync/config.yaml` (`TARGET_REGISTRY`)
- `preflight/clusters/in-cluster/config.yaml` (`REGISTRY_URL`)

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
| 2 | `image-sync` | TSB images to the local registry (1.14.3005 and 1.14.3020). Copies a version only if some of its images are missing |
| 3 | `mp-install-verify` | independent live checks of everything above |
| 3 | `mp-install-preflight-in-cluster` | the six preflight checks |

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

## 3. Images list

After image-sync, put all the image names from the catalog in `IMAGES` in
`preflight/clusters/in-cluster/config.yaml` and `IMAGE_NAMES` in `preflight/verify/config.yaml`:

```bash
kubectl -n preflight logs -f job/image-sync
curl -s http://localhost:5000/v2/_catalog | jq
```

## 4. Run the checks again

Change `RUN_ID` in `preflight/clusters/in-cluster/config.yaml` (preflight) or `preflight/verify/config.yaml` (verify), commit and push.

```bash
kubectl -n preflight logs job/mp-install-preflight
kubectl -n preflight get cm preflight-<RUN_ID> -o yaml | grep mp-install-preflight
kubectl -n preflight-verify logs job/mp-install-verify -c verify
```

The verify Job does not read the preflight result. It pulls images on the node, logs in to Vault as cert-manager and ESO,
signs a certificate, issues test certificates through both ClusterIssuers, reads the ESO secrets, and writes to Postgres and ES.

All checks must be PASS before the MP install.

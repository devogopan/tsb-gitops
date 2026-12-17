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
- `preflight/clusters/in-cluster/config.yaml` (`VAULT_ADDR`)

Registry address (`SETUP.md` section 4) goes in:

- `preflight/image-sync/config.yaml` (`TARGET_REGISTRY`)
- `preflight/clusters/in-cluster/config.yaml` (`REGISTRY_URL`)

## 2. cert-manager and ESO

```bash
kubectl -n argocd apply -f mp-install-argoCD-way/preflight/prereqs/appproject.yaml
kubectl -n argocd apply -f mp-install-argoCD-way/preflight/prereqs/cert-manager-application.yaml
kubectl -n argocd apply -f mp-install-argoCD-way/preflight/prereqs/eso-application.yaml
```

Wait until both are Synced and Healthy:

```bash
argocd app list
kubectl get clustersecretstore vault-backend      # READY True
```

If the customer has its own cert-manager, skip `cert-manager-application.yaml`.

## 3. Images

```bash
kubectl -n argocd apply -f mp-install-argoCD-way/preflight/image-sync-application.yaml
```

It syncs 1.14.3005 and 1.14.3020. It takes a while.

```bash
kubectl -n preflight logs -f job/image-sync -c sync-install
kubectl -n preflight logs -f job/image-sync -c sync-upgrade
curl -s http://localhost:5000/v2/_catalog | jq
```

Put all the image names from the catalog in `IMAGES` in `preflight/clusters/in-cluster/config.yaml`, then commit and push.

## 4. Checks

```bash
kubectl -n argocd apply -f mp-install-argoCD-way/preflight/applicationset.yaml
```

To run again, change `RUN_ID` in `preflight/clusters/in-cluster/config.yaml`, commit and push.

```bash
kubectl -n preflight logs job/mp-install-preflight
kubectl -n preflight get cm preflight-<RUN_ID> -o yaml | grep mp-install-preflight
```

All checks must be PASS before the MP install.

## 5. Independent verify

A second Job that does not read the preflight result. It tests each item by using it:
the node pulls the images, Vault login for cert-manager and ESO works, a certificate is signed,
cert-manager issues a test certificate, ESO delivers the secrets, Postgres and ES take a write.

Fill `VAULT_ADDR` and the image names in `preflight/verify/config.yaml`, push, then:

```bash
kubectl -n argocd apply -f mp-install-argoCD-way/preflight/verify-application.yaml
kubectl -n preflight-verify logs job/mp-install-verify -c verify
```

To run again, change `RUN_ID` in `preflight/verify/config.yaml`, commit and push.

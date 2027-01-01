# Run everything, in order

Cluster: `in-cluster` (this is the MP cluster, CP will be on the same cluster)

One file for a full run: MP preflight, MP install, MP postflight, CP preflight, CP install, CP postflight (with the traffic test).
It has only the commands and what to look for. The reasons and the troubleshooting are in the file named at each step.
Run every command from `tsb-gitops/` unless a `cd` says otherwise. Argo CD pulls from Git, so commit and push before each apply.

| Step | What | Detail |
|---|---|---|
| 0 | before every run | |
| 1 | MP preflight | `mp-install-argoCD-way/PREFLIGHT.md` |
| 2 | MP install | `mp-install-argoCD-way/install/INSTALL-MP.md` |
| 3 | MP postflight | `INSTALL-MP.md` section 5 |
| 4 | CP preflight | `cp-install-argoCD-way/PREFLIGHT-CP.md` |
| 5 | CP install | `cp-install-argoCD-way/install/INSTALL-CP.md` |
| 6 | CP postflight and traffic test | `INSTALL-CP.md` section 5 |
| 7 | start again from a clean state | |
| 8 | upgrade the MP to 1.14.3020 | `mp-upgrade-argoCD-way/UPGRADE-MP.md` |

## Find the Applications

Every Application has three labels, so the install and the upgrade are told apart: `tetrate.io/flow` (`install`, `upgrade`), `tetrate.io/plane` (`prereqs`, `mp`, `cp`), `tetrate.io/stage` (`preflight`, `install`, `postflight`; `upgrade` for the Application that applies the upgrade).

```bash
argocd app list -l tetrate.io/flow=install                                   # the 12 install Applications
argocd app list -l tetrate.io/flow=upgrade                                   # the upgrade (image-sync, checks, apply, postflight)
kubectl -n argocd get applications.argoproj.io -l tetrate.io/plane=cp --show-labels
kubectl -n argocd get applications.argoproj.io -l 'tetrate.io/flow=install,tetrate.io/stage in (preflight,postflight)'
```

## 0. Before every run

`SETUP.md` is done once (kind, Postgres, ES, Argo CD with the health setting for child Applications, registry, Vault). Then, each time:

```bash
argocd login <argocd-address> --username admin --password "$(cat mp-install-argoCD-way/argo-password)"   # do not print the password
kubectl get nodes
argocd app list
curl -s http://<vault-ip>:8200/v1/sys/health | jq '.initialized, .sealed'          # true, false
```

Render and test the manifests, then push. After a change to a `values.yaml`, `versions.yaml` or a customization, first run `./render.sh --all` in the same folder (it replaces `manifests/` and `values/` in place), then `./test.sh`, read `git diff`, and commit the generated files too:

```bash
(cd mp-install-argoCD-way/install && ./render.sh --check && ./test.sh --quick)
(cd cp-install-argoCD-way/install && ./render.sh --check && ./test.sh --quick)
git status                      # argo-password, argocd-passwd, passwd, mp-cluster.yaml must not be committed
git push
```

Values to have right (once, then they stay in Git):
- `REPLACE_VAULT_IP` is replaced everywhere (`mp-install-argoCD-way/PREFLIGHT.md` section 1).
- `cp-install-argoCD-way/preflight/config.yaml`: `CLUSTER_NAME`, `VAULT_ADDR`, `MP_CA_SHA256`.
- `cp-install-argoCD-way/install/environments/in-cluster/values.yaml`: `clusterName` is the same as `CLUSTER_NAME`.

## 1. MP preflight

```bash
kubectl -n argocd apply -f argocd-config/appproject-tsb.yaml
kubectl -n argocd apply -f mp-install-argoCD-way/preflight/prereqs/appproject.yaml
kubectl -n argocd apply -f mp-install-argoCD-way/root-application.yaml
argocd app list                                 # prereqs-root and its children, in waves
```

The waves: `cert-manager` and `external-secrets` (0), `pki` (1), `prereqs-image-sync` and `mp-secrets` (2), `mp-preflight` (3).
If a wave fails, fix it and run `argocd app sync prereqs-root`.

Pass when:

```bash
kubectl -n mp-preflight logs job/mp-preflight -c check | tail -5      # RESULT: pass
kubectl get clustersecretstore vault-backend                          # READY True
kubectl get clusterissuer                                             # vault-tsb-certs and vault-istio-ca, READY True
kubectl -n tsb get externalsecret,secret                              # admin, postgres, elastic credentials
```

To run the check again, change `RUN_ID` in `mp-install-argoCD-way/preflight/check/config.yaml`, push, and sync `mp-preflight`.

## 2. MP install

```bash
kubectl -n argocd apply -f mp-install-argoCD-way/install/argocd/mp-application.yaml
argocd app get mp                               # OutOfSync, nothing applied
argocd app sync mp
kubectl -n tsb get pods -w
```

About 8 to 10 minutes on the lab. The front envoy waits about 3 minutes for `tsb-certs`, and a few components restart once. Both are normal.

Pass when:

```bash
kubectl -n tsb get managementplane managementplane -o yaml | yq '.status.phase'      # INSTALLED
kubectl -n tsb get certificate                                                       # tsb-certs READY True
kubectl -n tsb get svc envoy                                                         # EXTERNAL-IP (MetalLB)
```

OAP is scaled to 0 in the lab values, so the phase and some component statuses may not reach INSTALLED. Remove the OAP overlay in
`mp-install-argoCD-way/install/environments/in-cluster/values.yaml` (and render, push) to run it.

## 3. MP postflight

```bash
kubectl -n argocd apply -f mp-install-argoCD-way/postflight/application.yaml
argocd app sync mp-postflight                   # runs the check at once. A CronJob runs it every hour
kubectl -n mp-postflight logs job/mp-postflight-now
kubectl -n mp-postflight get cm mp-postflight-last -o yaml | yq '.data'              # result, failures, warnings
```

Pass when `RESULT: pass`. With OAP scaled to 0 (`OAP_DEPLOYMENT` in `postflight/config.yaml`) the phase and the OAP component are WARN, not FAIL, as long as every other component is INSTALLED. Any other FAIL names what failed (`=== FAILED (n) ===`).

## 4. CP preflight

The ClusterSecretStore must allow `cp-preflight` and `istio-system` (it does, from step 1; after a change run `argocd app sync prereqs-root`).

```bash
kubectl -n argocd apply -f cp-install-argoCD-way/preflight/application.yaml
argocd app sync cp-preflight
kubectl -n cp-preflight logs job/cp-preflight
```

It creates the cluster in TSB, and in `istio-system` the Secrets `mp-certs`, `cluster-service-account` and (for a TLS ES) `es-certs`, plus the ExternalSecret `elastic-credentials`.

Pass when:

```bash
kubectl -n cp-preflight get cm cp-preflight-last -o yaml | yq '.data'                # result: pass
kubectl -n istio-system get secret,externalsecret                                    # mp-certs, cluster-service-account, elastic-credentials
```

## 5. CP install

```bash
kubectl -n argocd apply -f cp-install-argoCD-way/install/argocd/appproject.yaml
kubectl -n argocd apply -f cp-install-argoCD-way/install/argocd/cp-application.yaml
argocd app get cp                               # OutOfSync, nothing applied
argocd app sync cp
kubectl -n istio-system get pods -w
```

Pass when:

```bash
kubectl -n istio-system get controlplane controlplane -o yaml | yq '.status'         # phase INSTALLED, managementPlaneConnection.connected true
curl -sk -u admin:<password> https://<envoy-ip>:8443/v2/organizations/tetrate/clusters/<CLUSTER_NAME> | jq '.state'
```

With OAP scaled to 0, the phase FAILED, the lost `managementPlaneConnection` and the telemetry store are WARN, not FAIL. The XCP edge connection stays a FAIL: it is the real link to the MP.

## 6. CP postflight and traffic test

One sync runs the check, then deploys the test backend and the zbin-0 route from Git, then sends a request through the gateway.

```bash
kubectl -n argocd apply -f cp-install-argoCD-way/postflight/application.yaml
argocd app sync cp-postflight
kubectl -n cp-postflight logs job/cp-postflight-now        # the check
kubectl -n cp-postflight logs job/cp-traffic               # propagation, backend, gateway, 200 through the gateway
kubectl -n cp-postflight get cm cp-postflight-last cp-traffic-last -o yaml | yq '.data'
```

Pass when the traffic Job prints `RESULT: pass`. By hand:

```bash
curl -k -s https://zbin-0.aegle.info/ip --connect-to zbin-0.aegle.info:443:<t2-gateway EXTERNAL-IP>:443
```

`CONTINUE_ON_FAIL: "true"` in `cp-install-argoCD-way/postflight/config.yaml` lets the sync go on to the traffic test when the check fails (OAP off). Set `"false"` to stop on a FAIL.

## 7. Start again from a clean state

Reverse order. Keeps kind, Postgres, ES, Argo CD, Vault and the registry. The images stay in the registry, so image-sync skips the copy.
Nothing in this section is rehearsed on the lab. It removes every CRD of `tetrate.io` and `istio.io` and the Argo CD projects `tsb`, `mp-install-prereqs` and `cp-install`, so do not use it on a cluster that has other TSB or Istio installs.
It will be good to delete all mutating/validating webhooks associated with TSB. Else most deployments and MP/CP CRs will stay back.

```bash

k delete mutatingwebhookconfiguration xcp-edge-istio-system tsb-operator-control-plane-tier1 tsb-operator-control-plane-ingress tsb-operator-control-plane-egress tsb-operator-control-plane onboarding-operator istio-sidecar-injector-team-a-rev istio-sidecar-injector istio-sidecar-injector gateway-pod-xcp-edge-istio-system
k delete validatingwebhookconfiguration istio-validator-istio-system istio-validator-team-a-rev-istio-system onboarding-operator tsb-gitops-direct-webhook tsb-gitops-webhook tsb-operator-control-plane tsb-operator-control-plane-egress tsb-operator-control-plane-ingress tsb-operator-control-plane-tier1 xcp-edge-istio-system

# 6, 5: CP postflight and the test objects (cascade removes them, also the Tenant, Workspace and Group in TSB), then the CP
argocd app delete cp-postflight --cascade -y
kubectl delete ns cp-postflight tier2 app-httpbin --ignore-not-found
kubectl -n istio-system delete controlplane controlplane         # the operator removes the components. Wait for the pods to go
argocd app delete cp -y                                          # no cascade: remove the operator and the CRD next
kubectl delete -f cp-install-argoCD-way/install/manifests/in-cluster/1.14.3005/ --ignore-not-found

# 4: CP preflight, and the cluster in TSB
argocd app delete cp-preflight --cascade -y
kubectl -n istio-system delete externalsecret --all --ignore-not-found
kubectl -n cp-preflight delete externalsecret --all --ignore-not-found
kubectl delete ns cp-preflight xcp-multicluster --ignore-not-found
kubectl -n istio-system delete secret cluster-service-account mp-certs es-certs --ignore-not-found
curl -sk -u admin:<password> -X DELETE https://<envoy-ip>:8443/v2/organizations/tetrate/clusters/<CLUSTER_NAME>
curl -sk -u admin:<password> -X DELETE https://<envoy-ip>:8443/v2/organizations/tetrate/serviceaccounts/auto-cluster-<CLUSTER_NAME>

# the MP upgrade (this deletes the backup volume: copy the backups out first). The Application that applies it has no finalizer: kubectl, no cascade
kubectl -n argocd delete applications.argoproj.io mp-upgrade-in-cluster --ignore-not-found
argocd app delete mp-upgrade-preflight-in-cluster mp-upgrade-postflight-in-cluster mp-upgrade-image-sync-in-cluster --cascade -y
kubectl -n argocd delete appproject mp-upgrade mp-upgrade-images mp-upgrade-apply --ignore-not-found
kubectl delete ns mp-upgrade-preflight mp-upgrade-postflight mp-upgrade-image-sync --ignore-not-found
kubectl delete clusterrole,clusterrolebinding mp-upgrade-cluster-health mp-upgrade-backup-k8s-objects mp-upgrade-route-baseline mp-upgrade-postflight --ignore-not-found

# 3, 2: MP postflight, then the MP
k delete mutatingwebhookconfiguration tsb-operator-management-plane xcp-central-tsb
k delete validatingwebhookconfiguration tsb-operator-management-plane xcp-central-tsb
k delete validatingwebhookconfiguration cert-manager-webhook externalsecret-validate secretstore-validate tsb-mp-gitops-direct-webhook tsb-mp-gitops-webhook
k delete mutatingwebhookconfiguration cert-manager-webhook

argocd app delete mp-postflight --cascade -y
kubectl delete ns mp-postflight --ignore-not-found
kubectl -n tsb delete managementplane managementplane            # wait for the pods to go
argocd app delete mp -y
kubectl -n tsb delete deploy,svc,sa --all
kubectl delete crd managementplanes.install.tetrate.io

# 1: MP preflight (ExternalSecrets first: only the ESO controller can remove their finalizer)
argocd app delete prereqs-root -y
kubectl delete externalsecret --all -A --ignore-not-found
for a in mp-preflight mp-secrets prereqs-image-sync pki external-secrets cert-manager; do argocd app delete $a --cascade -y; done
kubectl delete ns mp-preflight image-sync cert-manager external-secrets --ignore-not-found
kubectl delete clusterrole,clusterrolebinding mp-preflight-check --ignore-not-found
kubectl delete clusterissuer,clustersecretstore --all --ignore-not-found
kubectl get validatingwebhookconfiguration,mutatingwebhookconfiguration -o name | grep -E 'cert-manager|external-secrets' | xargs kubectl delete
kubectl get crd -o name | grep -E 'cert-manager|external-secrets' | xargs kubectl delete

# the CRDs of Tetrate and Istio (after every Application, MP and CP above is gone: this removes any CR still left of these kinds)
kubectl get crd -o name | grep -E 'tetrate\.io|istio\.io' | xargs kubectl delete

# the Argo CD projects (last: a project with an Application in it cannot be deleted). The next run applies them again in steps 1 and 5.
kubectl -n argocd delete appproject tsb mp-install-prereqs cp-install mp-upgrade mp-upgrade-images mp-upgrade-apply --ignore-not-found
```

`kubectl delete ns tsb istio-system` only if nothing else is in them. On macOS `xargs -r` is not available (an error on an empty list is fine).
If a namespace stays in Terminating, see `mp-install-argoCD-way/PREFLIGHT.md` section 4.

Check that nothing is left, then start at step 1:

```bash
argocd app list
kubectl get ns | grep -E 'preflight|postflight|image-sync|cert-manager|external-secrets'
kubectl get crd | grep -E 'cert-manager|external-secrets|tetrate\.io|istio\.io'
kubectl -n argocd get appproject                                                     # only default
curl -sk -u admin:<password> https://<envoy-ip>:8443/v2/organizations/tetrate/clusters       # no cluster of this name (only if the MP is still up)
```

## 8. Upgrade the MP to 1.14.3020 (after steps 1 to 6)

The upgrade is its own set of folders, Applications, projects and namespaces, all in `mp-upgrade-argoCD-way/`. You edit nothing in the install folders.
The details and the reasons are in `mp-upgrade-argoCD-way/UPGRADE-MP.md`. The one version is `mp-upgrade-argoCD-way/upgrade/versions.yaml`.
To use another version, run `mp-upgrade-argoCD-way/upgrade/set-version.sh <version>` first: it sets it in all five places, renders and tests.

```bash
# 8.1 the images (Tetrate login from Vault, only while the Job runs)
(cd mp-upgrade-argoCD-way/image-sync && ./test.sh)
kubectl -n argocd apply -f mp-upgrade-argoCD-way/image-sync/appproject.yaml                      # once
kubectl -n argocd apply -f mp-upgrade-argoCD-way/image-sync/clusters/in-cluster/application.yaml
argocd app sync mp-upgrade-image-sync-in-cluster                 # the namespace mp-upgrade-image-sync must be in the ClusterSecretStore vault-backend (synced once)

# 8.2 the checks and backups
(cd mp-upgrade-argoCD-way/preflight && ./test.sh)
kubectl -n argocd apply -f mp-upgrade-argoCD-way/appproject.yaml                                 # once
kubectl -n argocd apply -f mp-upgrade-argoCD-way/preflight/clusters/in-cluster/application.yaml
argocd app sync mp-upgrade-preflight-in-cluster   # cluster-health, version-skew, image-check, backup-postgres, backup-k8s-objects, route-baseline
kubectl -n mp-upgrade-preflight get cm mp-upgrade-<RUN_ID> -o yaml | yq '.data'                  # every step: success
kubectl -n tsb get secret -o custom-columns=NAME:.metadata.name,VERSION:.metadata.resourceVersion > /tmp/secrets-before.txt

# 8.3 the upgrade. Retire the install's Application first, without cascade (no "mp" on a cluster where TSB was installed by hand)
(cd mp-upgrade-argoCD-way/upgrade && ./test.sh)
kubectl -n argocd delete applications.argoproj.io mp
kubectl -n argocd apply -f mp-upgrade-argoCD-way/upgrade/argocd/appproject.yaml                  # once
kubectl -n argocd apply -f mp-upgrade-argoCD-way/upgrade/argocd/mp-upgrade-application.yaml
argocd app diff mp-upgrade-in-cluster                            # only the operator image and two labels
argocd app sync mp-upgrade-in-cluster
kubectl -n tsb get managementplane managementplane -o yaml | yq '.status.tsbVersion, .status.phase'      # v1.14.3020, INSTALLED (FAILED with OAP at 0)

# 8.4 the check after the upgrade (one run, no CronJob)
(cd mp-upgrade-argoCD-way/postflight && ./test.sh)
kubectl -n argocd apply -f mp-upgrade-argoCD-way/postflight/clusters/in-cluster/application.yaml
argocd app sync mp-upgrade-postflight-in-cluster
kubectl -n mp-upgrade-postflight logs job/mp-upgrade-postflight                                  # RESULT: pass
kubectl -n tsb get secret -o custom-columns=NAME:.metadata.name,VERSION:.metadata.resourceVersion > /tmp/secrets-after.txt
diff /tmp/secrets-before.txt /tmp/secrets-after.txt              # no output: no Secret was changed
```

The install's hourly `mp-postflight` still expects 1.14.3005 after this, so it reports a FAIL for the version. That is the install's file: this upgrade does not edit it.
Find the Applications: `argocd app list -l tetrate.io/flow=upgrade` (install: `-l tetrate.io/flow=install`; plane `prereqs`, `mp`, `cp`; stage `preflight`, `install`, `postflight`, `upgrade`).
The CP is upgraded the same way later, in its own `cp-upgrade-argoCD-way/` (not written yet).

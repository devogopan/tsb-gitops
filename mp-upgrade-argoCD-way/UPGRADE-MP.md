# Upgrade the MP to 1.14.3020 (MP installed by `mp-install-argoCD-way/`)

Cluster: `in-cluster` (this is the MP cluster, CP will be on the same cluster)

The MP runs 1.14.3005 and is upgraded in place to 1.14.3020. Both versions are rendered already (`../mp-install-argoCD-way/install/manifests/in-cluster/`).
The rendered files differ only in the operator image tag and two labels (the CRD is identical), so the upgrade is: checks and backups, one line in the Application, a sync.
The CP is upgraded after the MP (`../cp-install-argoCD-way/install/INSTALL-CP.md`, section 7).

Everything runs from `tsb-gitops/` unless a path says otherwise.

## What is in this folder

Upgrades live in their own folder, apart from the installs, because there can be many clusters where TSB is installed.
This folder also holds an older, Helm-based upgrade flow (`README.md`, `environments/`, `argocd/applicationset.yaml`). It is not touched and not used here.
The upgrade of an MP installed by `mp-install-argoCD-way/` is this document and `preflight/`.

| Path | What |
|---|---|
| `appproject.yaml` | the Argo CD project `mp-upgrade`, for the preflight and the postflight: its own project, apart from the install projects. It allows only the kinds of these checks (no Secret, no Tetrate, Istio, ESO or cert-manager kinds) and six namespaces |
| `preflight/base/` | the checks for every cluster: the six hook Jobs, their RBAC, the namespace `mp-upgrade-preflight`, the backup volume, the supported version rules |
| `preflight/clusters/<cluster>/` | one folder per cluster: `config.yaml` (its settings and versions), `application.yaml` (the Application `mp-upgrade-preflight-<cluster>`, manual sync), `kustomization.yaml`. Now only `in-cluster` |
| `preflight/test.sh` | offline tests of the above (no cluster) |
| `postflight/` | the check after the upgrade, same layout as `preflight/`: `base/` (the Job, its RBAC, the namespace `mp-upgrade-postflight`, the script), `clusters/<cluster>/` (`config.yaml` with `TARGET_VERSION`, `application.yaml`: `mp-upgrade-postflight-<cluster>`, manual sync), `test.sh` |

The `mp` Application that the upgrade changes stays in its install project (`mp-install-prereqs`): only the checks have their own.

### Not mixed with the install

The upgrade Applications share nothing with the install ones: own project (`mp-upgrade`), own namespaces (`mp-upgrade-preflight`, `mp-upgrade-postflight`), own names (`mp-upgrade-...`, and `mp-upgrade-` in front of every object).
They need nothing of the install: no install Application, no `mp-postflight`. They work on a cluster where TSB was installed by hand; only its namespaces and Service names are settings (`config.yaml`).
The one step that needs Argo CD-installed TSB is section 2 (the edit of the `mp` Application). A cluster installed by hand is upgraded its own way, and then it uses section 3 (`mp-upgrade-postflight`).

### Find them

Every Application (install and upgrade) has three labels: `tetrate.io/flow` (`install` or `upgrade`), `tetrate.io/plane` (`prereqs`, `mp`, `cp`), `tetrate.io/stage` (`preflight`, `install`, `postflight`).

```bash
argocd app list -l tetrate.io/flow=upgrade
kubectl -n argocd get applications -l tetrate.io/flow=upgrade --show-labels
kubectl -n argocd get applications -l 'tetrate.io/flow=install,tetrate.io/stage in (preflight,postflight)'
```

To add a cluster: copy `preflight/clusters/in-cluster/` to `preflight/clusters/<name>/`, change `CLUSTER_NAME` and the versions in `config.yaml`, and the name, path and destination in `application.yaml`
(`destination.name` is the cluster name in Argo CD). Add the cluster and its namespaces to `destinations` in `appproject.yaml`. A cluster without the MP (or without the CP) needs the Roles of `tsb` (or `istio-system`) taken out of `base/`, so copy the base files for it. The same for a cluster without `image-sync` (no namespace `image-sync`): take the `image-sync` Role out of `rbac-image-check.yaml`; `image-check` then uses `IMAGE_NAMES`.

The steps come from the older `preflight/steps/` of this repo (they ran as one Application per step and per cluster). Here they are one Application, one namespace, and run in order.
A FAIL stops the sync, so the later steps do not run. Nothing here changes the MP.

| Wave | Step | What |
|---|---|---|
| 1 | `cluster-health` | nodes, storage, the MP and CP components, Postgres has a ready endpoint, the front envoy has an address, the registry answers |
| 2 | `version-skew` | the versions that run now are the ones declared, and the target is newer and within the supported distance. The CP must not be newer than the MP |
| 3 | `image-check` | every image of the target version is in the registry (a HEAD of each manifest: it copies and pulls nothing). The list comes from `image-sync` of the install (`image-sync/image-sync-images`, key = the target version), else `IMAGE_NAMES` from the config (a WARN: only those are checked). Missing images are named, with what to run |
| 4 | `backup-postgres` | a `pg_dump` of the TSB database into the backup volume, verified (gzip, trailer, size, sha256, read back) |
| 5 | `backup-k8s-objects` | the Tetrate, Istio, ESO and cert-manager objects as JSON into the backup volume |
| 6 | `route-baseline` | a request to every route of the routed namespaces, kept as a CSV to compare after the upgrade |

Some steps find nothing before the MP and CP exist (and `route-baseline` needs at least one route, for example the one of the CP traffic test). That is a FAIL of that step only.

Security: no Job has a permission on Secrets, none asks for a token, and the old Secret-metadata Roles of `backup-k8s-objects` are not carried over (`SECRET_NAMESPACES` is empty).
`backup-postgres` uses `kubectl exec` into the Postgres pod (the only `pods/exec` right, in `datastores`), and the pod's own environment gives the user, database and password, so the Job never holds them.
`./test.sh` checks all of this.

## 1. The checks and backups (before the upgrade)

Settings are in `preflight/clusters/in-cluster/config.yaml`. Check these first:

- `version-skew-config`: `TSB_VERSION` is the target (1.14.3020). `MP_VERSION` and `CP_VERSIONS` are what runs now (1.14.3005). Each Job reads the real version and FAILS if it differs.
- `image-check-config`: `IMAGE_REGISTRY_URL` is the registry as the pods see it. `IMAGE_NAMES` is the fallback list (the operator image) for a cluster where `image-sync` did not run.
  It checks `TSB_VERSION` from `version-skew-config`, so the target version is set in one place. If images are missing, it names them: set `UPGRADE_VERSION` in `mp-install-argoCD-way/preflight/image-sync/config.yaml` to the target and sync `prereqs-image-sync` (it copies them, with the Tetrate credentials from Vault that exist only while it runs), then sync this Application again.
- `cluster-health-config`: Postgres is the Service `postgres` in `datastores`. `ALLOW_SCALED_DOWN` is `true` for the lab: OAP at 0 replicas is a WARN, and so are the two connections the ControlPlane loses because of it (`managementPlaneConnection`, `telemetryStoreConnection`). The XCP edge must still be connected. Elasticsearch is not checked (a WARN).
- `route-baseline-config`: `ROUTE_NAMESPACES` is `app-httpbin`.
- `mp-upgrade-run`: `RUN_ID`. Change it to run all the steps again.

```bash
(cd mp-upgrade-argoCD-way/preflight && ./test.sh)
kubectl -n argocd apply -f mp-upgrade-argoCD-way/appproject.yaml                      # once
kubectl -n argocd apply -f mp-upgrade-argoCD-way/preflight/clusters/in-cluster/application.yaml
argocd app sync mp-upgrade-preflight-in-cluster
kubectl -n mp-upgrade-preflight get jobs
kubectl -n mp-upgrade-preflight logs job/cluster-health          # then version-skew, image-check, backup-postgres, backup-k8s-objects, route-baseline
kubectl -n mp-upgrade-preflight get cm mp-upgrade-<RUN_ID> -o yaml | yq '.data'      # one line per step: success or failed, the reason, the file and its sha256
```

Pass when every step says `success`. Fix a FAIL, and sync again (the Jobs are recreated). To run everything again, change `RUN_ID`, push, sync.

The backups are on the volume `mp-upgrade-backups` (250Mi). On kind it is a folder on the node disk: it protects against a Postgres volume problem, not against losing the node.
`KEEP_BACKUPS` keeps the newest 5 dumps. Copy the dump out of the cluster before the upgrade if you want it elsewhere. A restore is not automated (`pg_restore` by hand).

### Look at the backups

Nothing in the repo keeps a pod running on the volume. Start one by hand when you want to look, and delete it after. It mounts the volume read-only, has no service account token, and is not in Git (Argo CD does not touch it).

```bash
kubectl -n mp-upgrade-preflight run backups-ls --restart=Never --image=docker.io/alpine/k8s:1.34.13 --overrides='{"spec":{"automountServiceAccountToken":false,"containers":[{"name":"backups-ls","image":"docker.io/alpine/k8s:1.34.13","command":["sleep","3600"],"volumeMounts":[{"name":"b","mountPath":"/backups","readOnly":true}]}],"volumes":[{"name":"b","persistentVolumeClaim":{"claimName":"mp-upgrade-backups","readOnly":true}}]}}'
kubectl -n mp-upgrade-preflight wait --for=condition=Ready pod/backups-ls --timeout=60s
kubectl -n mp-upgrade-preflight exec backups-ls -- ls -lh /backups/postgres /backups/k8s /backups/routes
kubectl -n mp-upgrade-preflight exec backups-ls -- sh -c 'cd /backups/postgres && sha256sum -c *.sha256'          # the dumps still match their checksums
kubectl -n mp-upgrade-preflight delete pod backups-ls
```

| Folder | What |
|---|---|
| `/backups/postgres` | `<db>-<RUN_ID>-<time>.sql.gz` and its `.sha256` (the newest 5) |
| `/backups/k8s` | `k8s-<cluster>-<RUN_ID>-<time>.tar.gz`, the Tetrate, Istio, ESO and cert-manager objects as JSON |
| `/backups/routes` | the route baselines, one CSV and one log per run |

The volume is `ReadWriteOnce`: on a one-node cluster the pod can mount it while a Job does, on a bigger one it must land on the same node, or wait until the Job is done.
The dump is the whole TSB database, with its data: keep the copy you take out of the cluster as private as the database itself, and do not commit it.

Record the Secrets, to show after the upgrade that nothing touched them (this is by hand, with your own rights):

```bash
kubectl -n tsb get secret -o custom-columns=NAME:.metadata.name,VERSION:.metadata.resourceVersion > /tmp/secrets-before.txt
```

## 2. The upgrade (two files, one commit)

`mp-install-argoCD-way/install/test.sh` requires the Application and the install's postflight to name the same version, so both change together (on a cluster installed by hand, skip this table: change the version your own way):

| File | Change |
|---|---|
| `mp-install-argoCD-way/install/argocd/mp-application.yaml` | `path: .../manifests/in-cluster/1.14.3005` to `.../1.14.3020` |
| `mp-install-argoCD-way/postflight/config.yaml` | `EXPECTED_VERSION: "1.14.3005"` to `"1.14.3020"` |

```bash
(cd mp-install-argoCD-way/install && ./render.sh --check && ./test.sh --quick)
git commit ... && git push
kubectl -n argocd apply -f mp-install-argoCD-way/install/argocd/mp-application.yaml
argocd app diff mp                  # only the operator image and the two labels
argocd app sync mp
kubectl -n tsb get pods -w
```

`mp-postflight` (the install's hourly check) syncs by itself. Between the push and the end of the upgrade it prints a FAIL for the version. That is expected.
The operator restarts first, then the components roll to the new version. Wait for `.status.tsbVersion` to be `v1.14.3020` and the phase `INSTALLED`:

```bash
kubectl -n tsb get managementplane managementplane -o yaml | yq '.status.tsbVersion, .status.phase'
```

## 3. After the upgrade

The check of the upgrade is its own Application and namespace. Set `TARGET_VERSION` in `postflight/clusters/in-cluster/config.yaml` (1.14.3020), push, then:

```bash
(cd mp-upgrade-argoCD-way/postflight && ./test.sh)
kubectl -n argocd apply -f mp-upgrade-argoCD-way/postflight/clusters/in-cluster/application.yaml
argocd app sync mp-upgrade-postflight-in-cluster
kubectl -n mp-upgrade-postflight logs job/mp-upgrade-postflight          # lists every check, and what failed
kubectl -n mp-upgrade-postflight get cm mp-upgrade-postflight-last -o yaml | yq '.data'
kubectl -n tsb get secret -o custom-columns=NAME:.metadata.name,VERSION:.metadata.resourceVersion > /tmp/secrets-after.txt
diff /tmp/secrets-before.txt /tmp/secrets-after.txt          # no output: no Secret was changed
```

What `mp-upgrade-postflight` checks: the MP phase, every component, and the version is `TARGET_VERSION`; the Deployments, pods and certificates in `tsb`; the issuers, the ClusterSecretStore and the ExternalSecrets;
Vault and the front envoy (with its certificate chain); and that the ControlPlane on the cluster is connected to the MP (`CP_NAMESPACE` empty skips this). With OAP scaled to 0 (`OAP_DEPLOYMENT`, `CP_OAP_DEPLOYMENT` in its config) the MP phase, the OAP component and the lost `managementPlaneConnection` are WARN, not FAIL; the XCP edge stays a FAIL. It is read-only and has no permission on Secrets,
so the comparison of the Secrets above stays by hand. It has no CronJob: the hourly check of an installed MP is the install's `mp-postflight`. It runs at every sync.

In `preflight/clusters/in-cluster/config.yaml` set `MP_VERSION` to 1.14.3020 (and `CP_VERSIONS` after the CP is upgraded), and `TSB_VERSION` to the next target.
For a baseline to compare, change `RUN_ID` and sync `mp-upgrade-preflight-in-cluster` again: the new route baseline is a second CSV next to the first in `/backups/routes`
(the comparison is by hand, there is no compare step yet).

Then the CP: the same two edits in `cp-install-argoCD-way/` (`install/argocd/cp-application.yaml` and `postflight/config.yaml`), the same commands.

## 4. Rollback

The same two edits in the other direction, then apply the Application and `argocd app sync mp`.
The database is the open question: a patch release may or may not migrate the schema, and nothing here checks it. That is the reason for the dump. A restore is manual.

## 5. Changing the checks

Edit the file in `preflight/` (or `postflight/`), run its `test.sh`, commit, push, sync `mp-upgrade-preflight-in-cluster` (or `mp-upgrade-postflight-in-cluster`).
Rules for the steps (what each FAIL means) are in the Job scripts. The longer descriptions of the original steps are in `../preflight/*-Setup.md`.
These checks do not use the old steps: the two can exist in one cluster, because every name here starts with `mp-upgrade` (the namespace is `mp-upgrade-preflight`; ServiceAccounts, Roles, ClusterRoles, ConfigMaps and the volume start with `mp-upgrade-`).

## 6. Remove it

```bash
argocd app delete mp-upgrade-preflight-in-cluster mp-upgrade-postflight-in-cluster --cascade -y        # or: argocd app list -l tetrate.io/flow=upgrade -o name
kubectl -n argocd delete appproject mp-upgrade
kubectl delete ns mp-upgrade-preflight                         # this also deletes the backup volume and the backups on it. Copy them out first
kubectl delete ns mp-upgrade-postflight
kubectl delete clusterrole,clusterrolebinding mp-upgrade-cluster-health mp-upgrade-backup-k8s-objects mp-upgrade-route-baseline mp-upgrade-postflight --ignore-not-found
```

Nothing in this folder is run on the lab yet. What is checked: `preflight/test.sh` and `postflight/test.sh` (the files build, the order, the RBAC, the names). What is not:
the Jobs themselves in this namespace (they are copies of the old steps with new names), the image `devogopan/validate-routes:v2.0.1-go` of `route-baseline` (pulled from Docker Hub, by tag, not by digest),
the script of `postflight/` (a copy of the install's check with the ControlPlane section added; tested on sample data, not in a cluster), and `cluster-health` reading Postgres in `datastores` (the old step looked in `tsb`; the namespace is now a setting).

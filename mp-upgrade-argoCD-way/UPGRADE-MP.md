# Upgrade the MP to 1.14.3020

Cluster: `in-cluster` (this is the MP cluster, CP will be on the same cluster)

The MP runs 1.14.3005 and is upgraded in place to 1.14.3020. The upgrade is complete in this folder: its own images, checks, manifests, Application and postflight,
each with its own Argo CD project and namespace. It takes nothing from `mp-install-argoCD-way/` and you do not edit any file there. The one exception is one line of the install
that lets the upgrade's image-sync read the Tetrate login from Vault (section 1). So the install and the upgrade can be run by different teams, and it also works on a cluster where TSB was installed by hand (see "A cluster where TSB was installed by hand").
The CP is upgraded after the MP, with the same pattern later.

Everything runs from `tsb-gitops/` unless a path says otherwise.

## What is in this folder

This folder also holds an older, Helm-based upgrade flow (`README.md`, `environments/`, `argocd/applicationset.yaml` and the files next to them). It is not touched and not used here.

| Folder | What | Application | Project | Namespace |
|---|---|---|---|---|
| `image-sync/` | copies the images of the upgrade version to the registry, only if some are missing | `mp-upgrade-image-sync-<cluster>` | `mp-upgrade-images` | `mp-upgrade-image-sync` |
| `preflight/` | six checks and backups before the upgrade | `mp-upgrade-preflight-<cluster>` | `mp-upgrade` | `mp-upgrade-preflight` |
| `upgrade/` | its own copy of the render pipeline, the rendered manifests of the version, and the Application that applies them | `mp-upgrade-<cluster>` | `mp-upgrade-apply` | `tsb` (the MP's own) |
| `postflight/` | one check after the upgrade | `mp-upgrade-postflight-<cluster>` | `mp-upgrade` | `mp-upgrade-postflight` |

Every folder has its own `test.sh` (no cluster needed). The project `mp-upgrade` (preflight and postflight) is `appproject.yaml` in this folder; the other two are in their folders
(`image-sync/appproject.yaml`, `upgrade/argocd/appproject.yaml`). Each project allows only the kinds and namespaces of its folder, and none allows a Secret.
All the Applications have manual sync. To add a cluster: copy `clusters/in-cluster/` of the folder to `clusters/<name>/`, change the name, the settings and the destination in `application.yaml`
(`destination.name` is the cluster name in Argo CD), and add the cluster to the project's `destinations`. (`upgrade/` is per environment: `environments/<name>/`, see its `render.sh`.)

## The version

ONE version: `upgrade/versions.yaml`. Three more files and the Application path name it, and must agree. The tests fail if they do not. You do not edit them by hand: `upgrade/set-version.sh <version>` does (section 6).

| File | Setting |
|---|---|
| `image-sync/clusters/in-cluster/config.yaml` | `VERSION` |
| `preflight/clusters/in-cluster/config.yaml` | `TSB_VERSION` in `version-skew-config` (`image-check` reads it from there) |
| `postflight/clusters/in-cluster/config.yaml` | `TARGET_VERSION` |

The fourth place is the path of the Application (`upgrade/argocd/mp-upgrade-application.yaml`): `upgrade/manifests/in-cluster/<version>`. The install's files are not part of this.
`MP_VERSION` and `CP_VERSIONS` in the preflight config are what runs now. They are not the target.
For a newer version later, see section 6.

## Find the Applications

Every Application (install and upgrade) has three labels: `tetrate.io/flow` (`install` or `upgrade`), `tetrate.io/plane` (`prereqs`, `mp`, `cp`), `tetrate.io/stage` (`preflight`, `install`, `postflight`, and `upgrade` for the Application that applies it).

```bash
argocd app list -l tetrate.io/flow=upgrade
kubectl -n argocd get applications.argoproj.io -l tetrate.io/flow=upgrade --show-labels
kubectl -n argocd get applications.argoproj.io -l 'tetrate.io/flow=install,tetrate.io/stage in (preflight,postflight)'
```

## A cluster where TSB was installed by hand

The upgrade needs nothing of `mp-install-argoCD-way/`, but some parts assume what the install set up (cert-manager, ESO, Vault). What to do when they are not there:

| Part | What to do |
|---|---|
| `upgrade/` (apply) | **Make the values match the live MP first.** The ManagementPlane CR is rendered from `upgrade/environments/in-cluster/values.yaml`, which is a copy of the lab's install values. The first sync replaces the live spec with it. Edit the values to your live CR (hosts, secret names, issuers, overlays), run `./render.sh --all` and `./test.sh`, and read `argocd app diff mp-upgrade-in-cluster`: it must show only the operator image and two labels. No `mp` Application exists, so skip the line that retires it |
| `image-sync/` | Needs ESO, Vault and a ClusterSecretStore with the Tetrate login in `secret/tsb/tetrate`. Without them, do not use it: mirror the images yourself (`tctl install image-sync`). With another store, change `secretStoreRef` in `image-sync/base/externalsecrets.yaml` and add the namespace `mp-upgrade-image-sync` to that store's allowed namespaces |
| `preflight/` `image-check` | Without `image-sync` there is no image list: it then checks only `IMAGE_NAMES` (the operator image) and prints a WARN. The preflight does not need the `mp-upgrade-image-sync` namespace |
| `preflight/` the rest | Set the namespaces and Service names of Postgres, the front envoy and the registry in `config.yaml`. `CHECK_MP` and `CHECK_CP` say what runs on the cluster |
| `postflight/` | Without cert-manager, ESO or Vault, leave the setting empty and that check prints SKIP: `CHECK_CERTIFICATES: "false"`, `ISSUERS: ""`, `ESO_STORE: ""`, `VAULT_ADDR: ""`, `ENVOY_ADDR: ""`, and `CP_NAMESPACE: ""` without a ControlPlane. The MP phase, the components, the version and the workloads are always checked |

## 1. Copy the images (`image-sync/`)

Settings: `image-sync/clusters/in-cluster/config.yaml` (`VERSION`, the registry as the pods see it, `RUN_ID`). The Job looks up every image of the version in the registry and copies only when some are missing.
The Tetrate login comes from Vault (`secret/tsb/tetrate`) through ESO, into two Secrets that exist only while the Job runs. The Job deletes their ExternalSecrets at the end, also after a failure.

Vault: the namespace `mp-upgrade-image-sync` must be in the list of namespaces of the ClusterSecretStore `vault-backend`
(`mp-install-argoCD-way/preflight/prereqs/eso-store/clustersecretstore.yaml`). It is in that file already. The install team syncs it once (the Application `external-secrets` holds it),
or you add the namespace to the live store by hand. Vault itself needs no change.

```bash
(cd mp-upgrade-argoCD-way/image-sync && ./test.sh)
kubectl -n argocd apply -f mp-upgrade-argoCD-way/image-sync/appproject.yaml                      # once
kubectl -n argocd apply -f mp-upgrade-argoCD-way/image-sync/clusters/in-cluster/application.yaml
argocd app sync mp-upgrade-image-sync-in-cluster
kubectl -n mp-upgrade-image-sync logs job/image-sync                   # SKIP: all images are there, or SYNC: n missing, then the copy
kubectl -n mp-upgrade-image-sync get cm image-sync-images -o yaml | yq '.data | keys'        # the image list of the version
```

Skip it when the images are already in the registry (the `image-check` of the preflight looks anyway). On a cluster without Vault and ESO, mirror the images yourself (`tctl install image-sync`).

## 2. The checks and backups (`preflight/`)

Settings are in `preflight/clusters/in-cluster/config.yaml`. Check these first:

- `version-skew-config`: `TSB_VERSION` is the target (1.14.3020). `MP_VERSION` and `CP_VERSIONS` are what runs now (1.14.3005). Each Job reads the real version and FAILS if it differs.
- `image-check-config`: `IMAGE_REGISTRY_URL` is the registry as the pods see it. `IMAGE_NAMES` is the fallback list (the operator image) for a cluster where the upgrade's `image-sync` did not run.
  It checks `TSB_VERSION` from `version-skew-config`, so the target version is set in one place. If images are missing, it names them: sync `mp-upgrade-image-sync-in-cluster` (section 1), then sync this Application again.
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

The steps, in order (sync waves):

| Wave | Step | What |
|---|---|---|
| 1 | `cluster-health` | nodes, storage, the MP and CP components, Postgres has a ready endpoint, the front envoy has an address, the registry answers |
| 2 | `version-skew` | the versions that run now are the ones declared, and the target is newer and within the supported distance. The CP must not be newer than the MP |
| 3 | `image-check` | every image of the target version is in the registry (a HEAD of each manifest: it copies and pulls nothing). The list comes from the upgrade's own `image-sync` (`mp-upgrade-image-sync/image-sync-images`, key = the target version), else `IMAGE_NAMES` from the config (a WARN: only those are checked). Missing images are named, with what to run |
| 4 | `backup-postgres` | a `pg_dump` of the TSB database into the backup volume, verified (gzip, trailer, size, sha256, read back) |
| 5 | `backup-k8s-objects` | the Tetrate, Istio, ESO and cert-manager objects as JSON into the backup volume |
| 6 | `route-baseline` | a request to every route of the routed namespaces, kept as a CSV to compare after the upgrade |

Some steps find nothing before the MP and CP exist (and `route-baseline` needs at least one route, for example the one of the CP traffic test). That is a FAIL of that step only.

Security: no Job has a permission on Secrets, none asks for a token, and the old Secret-metadata Roles of `backup-k8s-objects` are not carried over (`SECRET_NAMESPACES` is empty).
`backup-postgres` uses `kubectl exec` into the Postgres pod (the only `pods/exec` right, in `datastores`), and the pod's own environment gives the user, database and password, so the Job never holds them.
`preflight/test.sh` checks all of this.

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

## 3. The upgrade (`upgrade/`)

Record the Secrets first, to show after the upgrade that nothing touched them (by hand, with your own rights):

```bash
kubectl -n tsb get secret -o custom-columns=NAME:.metadata.name,VERSION:.metadata.resourceVersion > /tmp/secrets-before.txt
```

If TSB was installed by `mp-install-argoCD-way/`, the install's Application `mp` owns the MP objects. Retire it first, WITHOUT cascade (it has no finalizer, so the MP keeps running).
Two Applications on the same objects would fight, and a sync of `mp` would take the MP back to 1.14.3005. On a cluster where TSB was installed by hand there is no `mp`: skip that line.

```bash
(cd mp-upgrade-argoCD-way/upgrade && ./test.sh)
kubectl -n argocd get applications.argoproj.io mp                       # is there one?
kubectl -n argocd delete applications.argoproj.io mp                    # no cascade: kubectl, not "argocd app delete"
kubectl -n argocd apply -f mp-upgrade-argoCD-way/upgrade/argocd/appproject.yaml                 # once
kubectl -n argocd apply -f mp-upgrade-argoCD-way/upgrade/argocd/mp-upgrade-application.yaml
argocd app diff mp-upgrade-in-cluster                      # only the operator image and two labels
argocd app sync mp-upgrade-in-cluster
kubectl -n tsb get pods -w
```

The operator restarts first, then the components roll to the new version. Wait for `.status.tsbVersion` to be `v1.14.3020` and the phase `INSTALLED` (phase FAILED with OAP at 0 is expected, it is a WARN in the postflight):

```bash
kubectl -n tsb get managementplane managementplane -o yaml | yq '.status.tsbVersion, .status.phase'
```

The install's own `mp-postflight` (the hourly check of the install) still expects 1.14.3005 and prints a FAIL for the version until the install team changes it. That is theirs: this upgrade does not edit it.

## 4. After the upgrade (`postflight/`)

One check, its own Application and namespace. No CronJob: it runs at each sync. `TARGET_VERSION` in `postflight/clusters/in-cluster/config.yaml` is 1.14.3020.

```bash
(cd mp-upgrade-argoCD-way/postflight && ./test.sh)
kubectl -n argocd apply -f mp-upgrade-argoCD-way/postflight/clusters/in-cluster/application.yaml
argocd app sync mp-upgrade-postflight-in-cluster
kubectl -n mp-upgrade-postflight logs job/mp-upgrade-postflight          # lists every check, and what failed
kubectl -n mp-upgrade-postflight get cm mp-upgrade-postflight-last -o yaml | yq '.data'
kubectl -n tsb get secret -o custom-columns=NAME:.metadata.name,VERSION:.metadata.resourceVersion > /tmp/secrets-after.txt
diff /tmp/secrets-before.txt /tmp/secrets-after.txt          # no output: no Secret was changed
```

What it checks: the MP phase, every component, and the version is `TARGET_VERSION`; the Deployments, pods and certificates in `tsb`; the issuers, the ClusterSecretStore and the ExternalSecrets;
Vault and the front envoy (with its certificate chain); and that the XCP edge of the ControlPlane on the cluster is connected to the MP (`CP_NAMESPACE` empty skips this).
With OAP scaled to 0 (`OAP_DEPLOYMENT`, `CP_OAP_DEPLOYMENT` in its config) the MP phase, the OAP component and the lost `managementPlaneConnection` are WARN, not FAIL; the XCP edge stays a FAIL.
It is read-only and has no permission on Secrets, so the comparison of the Secrets above stays by hand.

Then, in `preflight/clusters/in-cluster/config.yaml`, set `MP_VERSION` to 1.14.3020 (and `CP_VERSIONS` after the CP is upgraded).
For a baseline to compare, change `RUN_ID` and sync `mp-upgrade-preflight-in-cluster` again: the new route baseline is a second CSV next to the first in `/backups/routes`
(the comparison is by hand, there is no compare step yet).

## 5. Rollback

The database is the open question: a patch release may or may not migrate the schema, and nothing here checks it. That is the reason for the dump. A restore is manual.
For the MP objects: retire the upgrade Application without cascade (`kubectl -n argocd delete applications.argoproj.io mp-upgrade-in-cluster`), then the install team applies the install's `mp` Application again
(`kubectl -n argocd apply -f mp-install-argoCD-way/install/argocd/mp-application.yaml`, path 1.14.3005) and syncs it. On a cluster installed by hand, roll back your own way.

## 6. The next version

One command, in `upgrade/`. It edits the five places (the table under "The version"), deletes the old render, renders the new version, and runs the four `test.sh`:

```bash
cd mp-upgrade-argoCD-way/upgrade
./set-version.sh 1.14.3025              # the chart must exist; it needs the network for the render
git diff                                # five config files, and the new manifests/ and values/
git add -A . .. && git commit && git push
```

It checks all five places before it changes any (a place that does not name the current version stops it, and nothing is changed), and it does not touch `MP_VERSION` and `CP_VERSIONS`
(what runs now; you set them after the upgrade). `./set-version.sh <version> --no-render` only edits, without the network. It does `in-cluster` only: for another cluster it names the folders
you edit by hand the same way. The hand edit is still checked by the tests, so a missed place fails.
The CP is the same pattern in its own `cp-upgrade-argoCD-way/` (not written yet).

## 7. Changing the checks

Edit the file in the folder, run its `test.sh`, commit, push, sync the Application.
Rules for the steps (what each FAIL means) are in the Job scripts. The longer descriptions of the original steps are in `../preflight/*-Setup.md`.
These checks do not use the old steps: the two can exist in one cluster, because every name here starts with `mp-upgrade` (the namespaces are `mp-upgrade-image-sync`, `mp-upgrade-preflight`, `mp-upgrade-postflight`; ServiceAccounts, Roles, ClusterRoles, ConfigMaps and the volume start with `mp-upgrade-`, except the copy of image-sync, which keeps its own names in its own namespace).

## 8. Remove it

```bash
argocd app list -l tetrate.io/flow=upgrade                                   # what there is
kubectl -n argocd delete applications.argoproj.io mp-upgrade-in-cluster                   # no cascade: the MP keeps running
argocd app delete mp-upgrade-preflight-in-cluster mp-upgrade-postflight-in-cluster mp-upgrade-image-sync-in-cluster --cascade -y
kubectl -n argocd delete appproject mp-upgrade mp-upgrade-images mp-upgrade-apply
kubectl delete ns mp-upgrade-preflight                         # this also deletes the backup volume and the backups on it. Copy them out first
kubectl delete ns mp-upgrade-postflight mp-upgrade-image-sync
kubectl delete clusterrole,clusterrolebinding mp-upgrade-cluster-health mp-upgrade-backup-k8s-objects mp-upgrade-route-baseline mp-upgrade-postflight --ignore-not-found
```

Not the same command for `mp-upgrade-in-cluster`: a cascade delete of it would remove the Management Plane. Use `kubectl` (no finalizer), as shown.

Nothing in this folder is run on the lab yet. What is checked: the `test.sh` of each folder (the files build, the order, the RBAC, the names, the version in every place, and the scripts on sample data).
What is not: the Jobs themselves in their namespaces (copies of the old steps with new names), the image `devogopan/validate-routes:v2.0.1-go` of `route-baseline` (pulled from Docker Hub, by tag, not by digest),
the image-sync of the upgrade in the cluster (a copy of the install's, with one version), the takeover of the MP objects from `mp` by `mp-upgrade-in-cluster` (two different Application names on the same objects), and the scripts of the postflight and image-check (tested on a stub `kubectl`).

# MP upgrade, Helm way

A Kubernetes Job runs the same `helm upgrade` you would run by hand. `helm list` and `helm history` stay correct by themselves.
There is no Argo CD in this flow. (To trigger it from Argo CD, put `job/` in an Application and sync with a new `ACTION`/`CHART_VERSION`.
You then lose Argo CD's diff and drift view of the real objects, because it only tracks the Job.)

| File | What it is |
|---|---|
| `mp-customization.yaml` | Visa's 1.14 changes to the ManagementPlane CR (Ansible task list, read as it is) |
| `mp-customization-extra.yaml` | extra 1.14 change found in the lab, same format, applied after Visa's file: `certIssuer.selfSigned` moves to `certIssuer.defaultIssuer.selfSigned` (the 1.14 operator rewrites it by itself) |
| `values/mp-values-base.yaml` | the lab's 1.12.11 values (`spec`, `image.registry`). **No `secrets:`** |
| `make-values.sh <version>` | base values (+ the customization for 1.14.x) -> `job/mp-values.yaml` |
| `apply-customization.sh` | runs the tasks of `mp-customization.yaml` on a values file (needs `yq` and `python3`) |
| `run-job.sh upgrade <version>` / `run-job.sh rollback [revision]` | builds the values, deletes the old Job, applies `job/`, follows the log |
| `job/` | namespace `mp-upgrade`, ServiceAccount + cluster-admin binding, `config.yaml` (what to do), the Job, `upgrade.sh` (what runs in it), the values ConfigMap |

The Job (image `alpine/k8s`, which has helm, kubectl and yq) does this:

1. checks the Helm release `mp` exists in `tsb` and prints its history;
2. **upgrade:** checks that no Secret of the current release would be deleted, then `helm upgrade --atomic` with `job/mp-values.yaml`
   and the secrets file. With `--atomic`, if the operator is not ready within 10 minutes Helm rolls back by itself;
3. **rollback:** `helm rollback` to the given revision (default: the previous one);
4. prints the release and the Deployment images.

Helm hooks run normally (the Job does not pass `--no-hooks`). The 1.14.3005 MP chart has none that run on upgrade.

## Before you start (once)

1. Tools where you run `run-job.sh`: `kubectl`, `kustomize` support in kubectl (`apply -k`), `yq` v4 (mikefarah), `python3`.
2. **1.14.3005 images** must be in the registry the values point to (`localhost:5000`): the operator image and everything in the chart's `images.txt`.
3. The cluster must be able to pull `docker.io/alpine/k8s` and reach the chart repo
   (`job/config.yaml` `CHART_REPO`, `job/kustomization.yaml` `images:`; use your mirror if it cannot).
4. **The secrets Secret**, made from your original lab values and never put in Git. Use the same passwords as the running system:
   ```
   yq 'select(documentIndex == 0) | {"secrets": .secrets}' ../../install-helm-way/onboard-MP/values-mp.yaml > ~/mp-secrets-values.yaml
   chmod 600 ~/mp-secrets-values.yaml
   kubectl create namespace mp-upgrade
   kubectl -n mp-upgrade create secret generic mp-secrets-values --from-file=secrets-values.yaml=$HOME/mp-secrets-values.yaml
   ```
   (`select(documentIndex == 0)` matters: the lab file ends with a second, empty YAML document that would turn `secrets` into `null`.)
   The chart renders its Secrets only when `secrets:` is given. If it is not given, `helm upgrade` deletes the live `postgres-credentials`,
   `elastic-credentials` and `admin-credentials`. The Job stops before that happens.

## Upgrade to 1.14.3005

```
cd mp-upgrade-helm-way
./run-job.sh upgrade 1.14.3005
```

(For OpenSearch set `OPENSEARCH_INSTANCE=host:port` and `OPENSEARCH_MTLS_CLIENT_CN=<cn>` first. In the lab leave them unset: those tasks are skipped.)

The script prints which customization tasks were applied or skipped, then the Job log. Optional: `git diff job/mp-values.yaml job/config.yaml`
and commit them as the record of the run. In the lab, the CR gains `apiServer ... env: []`, `webUI ... env: []` and
`frontEnvoy ... overlays: []`, because the lab CR has no such entries for the tasks to remove. They are empty lists and harmless.

A green Job means Helm finished and the operator Deployment is ready. It does **not** mean TSB has finished upgrading. Watch the real components:

```
helm list -n tsb                                   # mp ... managementplane-1.14.3005, revision 2
helm history mp -n tsb
kubectl -n tsb get deploy -o wide                  # images move to 1.14.3005
kubectl -n tsb get pods -w
kubectl -n tsb get managementplane managementplane -o yaml     # read the status conditions
```

If the Job fails: read its log (`kubectl -n mp-upgrade logs job/mp-upgrade`) and `helm history mp -n tsb`. After a failed atomic upgrade, Helm has already
rolled back to revision 1 (history shows `superseded` and `failed`). A release stuck in `pending-upgrade` needs a person:
`helm rollback mp <last good revision> -n tsb`.

## Rollback

The database is not part of this. The 1.14 MP may already have migrated it (see the runbook).

```
helm history mp -n tsb                       # pick the revision that is 1.12.11 (deployed before the upgrade)
cd mp-upgrade-helm-way
./run-job.sh rollback                        # the previous revision
./run-job.sh rollback 1                      # or a named revision
```

Or by hand, without the Job: `helm rollback mp 1 -n tsb --wait --timeout 10m`.
`helm rollback` re-applies the old release's manifests, including the old ManagementPlane spec, and creates a new revision.
Check the pods and the `ManagementPlane` status afterwards, as above.

CRDs are not touched by Helm on upgrade or rollback. They are identical between 1.12.11 and 1.14.3005.

## Clean up

The Job holds cluster-admin only while it exists. After the upgrade (or when you stop):

```
kubectl delete clusterrolebinding mp-upgrade
kubectl delete namespace mp-upgrade          # also removes the secrets Secret
```

`run-job.sh` creates both again next time (create the secrets Secret again too).

## Rules and traps

- Never put `secrets:` in `values/` or `job/`. `make-values.sh` stops if it finds it.
- The Job needs cluster-admin: Helm can only create a ClusterRole whose permissions the caller already has. This is the main cost of this approach.
- Nobody sees the rendered object changes before the upgrade (no Git diff of manifests). If you want that, run `helm template` yourself with the same values first.
- If someone runs `helm upgrade` by hand later with different values, nothing records it except `helm history`.
- If `mp-customization.yaml` changes in a way `apply-customization.sh` does not understand, the script stops instead of skipping it.

## Not verified

`make-values.sh`, the customization, the kustomize build and the Job script's checks (including the "Secret would be deleted" stop) were tested locally,
the script with stubbed `helm` and `kubectl`. Nothing here has been run in a cluster. I could not check that the `alpine/k8s:1.34.13` image has `helm`
and `yq`; the Job stops with "missing tool in image" if not.

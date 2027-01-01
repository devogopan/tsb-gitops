# MP upgrade, Argo CD way

> Two upgrade flows are in this folder. This README is the Helm-based one (`environments/`, `active.yaml`). For an MP installed by `mp-install-argoCD-way/` (rendered manifests, no Helm),
> the checks, backups and steps are in `UPGRADE-MP.md` and `preflight/`.

Every TSB version you may run or roll back to is **rendered ahead of time** into plain YAML and committed. Which version a cluster
runs is **one line in one file**. Argo CD applies the folder that line points at. Argo CD never runs Helm, so Helm's `lookup()`
cannot overwrite the Secrets, and every upgrade and rollback is reviewed as a Git diff.

```
environments/<env>/values.yaml   (your env variables and Kubernetes spec)
        + customizations/*       (partial values files / yq expressions, chosen per version in versions.yaml)
                      |
                      |  ./render.sh --all          (only when one of the above changes, not at upgrade time)
                      v
values/<env>/<version>.yaml      manifests/<env>/<version>/*.yaml        all versions, all committed
                                              ^
environments/<env>/active.yaml:  version: 1.14.3012
                      |  ApplicationSet (argocd/applicationset.yaml) points the Application at manifests/<env>/1.14.3012
                      v
        argocd app sync  (manual)  ->  cluster   ->  ./verify.sh <env>  ->  ./record-in-helm.sh <env> <version> (helm list)
```

## Layout

```
versions.yaml                 versions to render, which customization files each version gets (common, family, exact version), the allowed hops
customizations/
  all.yaml                    every version: a no-restart marker (envoy Service annotation)
  1.12.yaml  1.14.yaml        per family: apiServer env TSB_MIGRATION_RUNTIME_CLUSTER_HIERARCHY_BATCH_SIZE, webUI pod annotation, envoy Service annotation
  1.14.3012.yaml              that one version only: one more Service annotation
  1.14-certissuer.yq          1.14 only: certIssuer.selfSigned moves under defaultIssuer (the 1.14 operator does it too)
environments/
  lab/                        the real test cluster. values.yaml (= the active variant), values-og.yaml, values-test.yaml, active.yaml  -> deployed by Argo CD
  visa-np1/                   render-only test set 1 (from samples/mp1.yaml, sanitized). values.yaml
  visa-np2/                   render-only test set 2 (from samples/mp2.yaml, sanitized). values.yaml
values/<env>/<version>.yaml   generated: the environment's values after the customizations
manifests/<env>/<version>/    generated: the 6 objects Argo CD applies (operator Deployment, RBAC, Service, ServiceAccount, the CR)
crds/<version>/               generated: the chart's CRDs (information, see Rules)
argocd/applicationset.yaml    one Application per environment that has an active.yaml
render.sh  test.sh  verify.sh  check-hop.sh  import-cr.sh  record-in-helm.sh  apply-customization.sh
```

An environment is **deployed** only if it has `active.yaml`. Without it, it is rendered and tested but never reaches a cluster.
Never edit `values/` or `manifests/` by hand: `./test.sh` reports it as stale.

The three environments are test sets for different shapes of CR:

| Environment | Source | What it exercises |
|---|---|---|
| `lab` | the Helm lab | real cluster. Elasticsearch 7 over http, `certIssuer.selfSigned`, `frontEnvoy` at 1 replica (single node), apiServer env `TSB_MIGRATION_RUNTIME_HIERARCHY_BATCH_SIZE=100` |
| `visa-np1` | `samples/mp1.yaml` | LDAP, `TSB_DISABLE_SEGMENTATION` on apiServer and webUI, frontEnvoy overlays (image patch **and** a Service nodePort), an oap overlay, a Service `type`. Env `TSB_MIGRATION_RUNTIME_HIERARCHY_BATCH_SIZE=200`. Tests that overlays **merge into** existing lists and maps |
| `visa-np2` | `samples/mp2.yaml` | CR named `tsbmgmtplane`, Elasticsearch version 6, an extra apiServer env, frontEnvoy hostPort patches. Env `TSB_MIGRATION_RUNTIME_HIERARCHY_BATCH_SIZE=300`. Tests a different CR name and shape |

Each environment sets its own **real** env variable on the apiServer, `TSB_MIGRATION_RUNTIME_HIERARCHY_BATCH_SIZE` (100, 200, 300: the batch size of the hierarchy migration;
`bridge/pkg/env/features.go`, a positive integer, default 100). That is the "multiple sets of env variables": the same customizations are applied to three different
CRs and each keeps its own values. Visa's customization file is **not used** here, and nothing in this flow uses Ansible.

**`visa-np1` and `visa-np2` live only on your laptop.** `.gitignore` excludes `environments/visa-*/`, `manifests/visa-*/` and `values/visa-*/`, so they are never committed.
`./test.sh` and `./render.sh` use them when the folders exist and skip them when they do not (a fresh clone tests `lab` only; the golden checks for a missing
environment are skipped). To recreate one: copy a CR to `cr.yaml`, `./import-cr.sh cr.yaml visa-np1`, add the `TSB_MIGRATION_RUNTIME_HIERARCHY_BATCH_SIZE` env, `./render.sh visa-np1 --all`.

The two Visa-shaped sets had their host names, LDAP DNs, group names, registries and database names replaced by `example.com`
style names when they were imported, so they are safe in Git. The originals in `samples/` are untouched.

## Everyday operations

**Upgrade or roll back.** Edit the one line, check, push, sync:

```
vi environments/lab/active.yaml        # version: 1.14.3012        (the only line you change)
./check-hop.sh lab                     # is this hop allowed (versions.yaml)? do the files exist?
./test.sh --quick
git add -A . && git commit -m "lab: 1.14.3012" && git push
# the ApplicationSet re-reads Git every minute, then:
argocd app diff mp                     # review exactly what changes
argocd app sync mp --retry-limit 2 --retry-backoff-duration 60s                     # no --prune
./verify.sh lab --wait 900             # waits until the real components are up on that version
SECRETS_MODE=keep ./record-in-helm.sh lab 1.14.3012      # helm list shows it
./verify.sh lab
```

**Change a value** (an env variable, a resource limit, any Kubernetes spec): edit `environments/<env>/values.yaml`, then
`./render.sh <env> --all`, `./test.sh`, review `git diff manifests/`, commit. Every version folder of that environment is rebuilt,
but only the active one is applied.

**Add a version:** add it to `versions:` in `versions.yaml` (and its entry, and where it may be entered from, under `hops:`),
run `./render.sh --all` and `./test.sh`, commit. Push its images to the registry before you switch to it.
If `render.sh` says the CRDs differ, apply them before that hop (see Rules).

**Add an environment** from a live CR:

```
kubectl -n tsb get managementplane -o yaml > cr.yaml
./import-cr.sh cr.yaml visa-prod          # writes environments/visa-prod/values.yaml
# read values.yaml (internal names!)
./render.sh visa-prod --all && ./test.sh
# to deploy it: create environments/visa-prod/active.yaml (version, appName, server)
```

`import-cr.sh` keeps only `.spec` (plus `image.registry` from `spec.hub`, and the CR name when it is not `managementplane`).
The checks in section 4 of `test.sh` marked "golden" are written for the three sample environments; add yours there if you want them pinned.

**Customizations.** A customization is a change that goes with a TSB version rather than with one environment. There are two kinds of file in `customizations/`,
told apart by the extension. No scripting, no templating, no Ansible:

| File | What it is | How it is applied |
|---|---|---|
| `*.yaml` | a partial values file. Only a top-level `spec:` is allowed | deep-merged into the environment's values: maps merge key by key, **lists are appended**, scalars are replaced |
| `*.yq` | a plain [yq](https://mikefarah.gitbook.io/yq) expression | for what a merge cannot do (rename, move, delete). Run against the values |

`versions.yaml` says which files a version gets, in this order: `common` (all versions), then `families."<major>.<minor>"`, then `patches."<exact version>"`.
Each file is applied once, to a copy of the environment's `values.yaml`, by `render.sh` (through `apply-customization.sh <file> <values>`, which you can also run by hand on a scratch copy).
It refuses a second YAML document, a top-level key other than `spec`, an unknown extension, and anything that adds `secrets:`.

The harmless test customizations, and what each version carries. The env variables are real TSB settings (read in `bridge/pkg/env/features.go`,
identical in 1.12.8, 1.12.11, 1.14.3005 and 1.14.3012) with valid values: they only change the size of a database migration batch. The annotations are inert:

| Version | `customizations/` applied | apiServer env `TSB_MIGRATION_RUNTIME_CLUSTER_HIERARCHY_BATCH_SIZE` | webUI pod annotation `gitops-upgrade-test/family` | envoy Service annotations | `certIssuer` |
|---|---|---|---|---|---|
| 1.12.8, 1.12.11 | `all`, `1.12` | `100` | `1.12` | `customized=true`, `family=1.12` | `selfSigned` |
| 1.14.3005 | `all`, `1.14`, `1.14-certissuer.yq` | `200` | `1.14` | `customized=true`, `family=1.14` | `defaultIssuer.selfSigned` |
| 1.14.3012 | the above plus `1.14.3012` | `200` | `1.14` | the above plus `patch=3012` | `defaultIssuer.selfSigned` |

So every hop has a visible, predictable effect: 1.12.8 -> 1.12.11 changes no CR content (labels and operator image only), 1.14.3005 -> 1.14.3012 adds one Service
annotation and restarts nothing but the operator, 1.12.11 -> 1.14.3005 flips the family markers and moves `certIssuer`. A rollback flips them back.
The markers are harmless: a batch size of 100 is TSB's own default and 200 is just a larger valid batch, the annotations are inert, and nothing changes capacity or behaviour you would notice.

Where the fields come from (not from Visa's file): `podAnnotations`, `env` (Deployment) and `annotations` (Service) of `components.<c>.kubeSpec`
are in `api/install/kubernetes/k8s.proto` of the `tetrate` repo at the `1.14.3005` and `1.14.3012` tags, and in the earlier `tetrateio/api` Go module versions
in the local module cache (mid-2025, the 1.12 line). The 1.12.8 and 1.12.11 tags do not carry the API as source (it is a Go dependency), so the 1.12 side rests on those module versions
and on the 1.12.x install reference you gave me (https://docs.tetrate.io/service-bridge/1.12.x/refs/install). If a 1.12 operator rejects one of them, the CR status
shows it in B4: fix the file, re-render.

**Write your own** (for a real change): copy `customizations/1.14.yaml`, keep only what you need under `spec:`, name it, list it in `versions.yaml`, then
`./render.sh --all && ./test.sh`. A test marks a customization file that `versions.yaml` does not list as a dead file.
To try one without touching the repo: `cp environments/lab/values.yaml /tmp/v.yaml && ./apply-customization.sh customizations/1.14.yaml /tmp/v.yaml && yq '.spec' /tmp/v.yaml`.
Remember a list is appended: if the environment already has the same `env` name, the CR gets it twice.

For a real hop to 1.14, `oap.spmAgentReceiverEnabled` must match the control plane. The 1.12.x reference says it must be true if the SPM Agent is active in the CP,
and that the OAP fails to start otherwise. Check the CPs first. (Visa's runbook sets it; this repo does not.)
The live CR in `samples/mp1.yaml` carries `argocd.argoproj.io/sync-options: Replace=true`. Nothing here renders metadata, so it is not carried over. Do not add it:
a replace sync deletes and recreates the CR, which has a finalizer.

## Before you start (once)

1. **Argo CD tracks by annotation.** The chart puts `app.kubernetes.io/instance: mp` on its Secrets too. With the default label tracking,
   Argo CD would treat those Secrets as part of the app that can be pruned (we saw this in the lookup test).
   ```
   kubectl -n argocd get cm argocd-cm -o jsonpath='{.data.application\.resourceTrackingMethod}'; echo     # must print: annotation
   kubectl -n argocd patch cm argocd-cm --type merge -p '{"data":{"application.resourceTrackingMethod":"annotation"}}'   # if not
   kubectl -n argocd rollout restart statefulset argocd-application-controller      # (a deployment in older Argo CD versions)
   ```
   This applies to every Application on that Argo CD.
2. **Argo CD 2.5 or newer with the ApplicationSet controller** (`goTemplate`). `argocd version` shows it.
3. **Tools** where you run the scripts: `bash` (3.2 is fine), `helm` (3.17 or newer for `record-in-helm.sh`), `yq` v4 (mikefarah), `python3`, `kubectl`, `git`.
4. **Images** of the target version must be in the registry the values point to: the operator image and every component image of the chart's `images.txt`.
   Check the operator tags of the lab registry:
   ```
   for v in 1.12.8 1.12.11 1.14.3005 1.14.3012; do echo -n "$v: "; curl -s localhost:5000/v2/tsboperator-server/tags/list | grep -o "\"$v\"" || echo MISSING; done
   ```
5. The Git repo is reachable from Argo CD (`argocd/applicationset.yaml` uses the HTTPS URL; add credentials if the repo is private).
6. **Mark the live Secrets "keep" for Helm** (manual, once). Needed only for `record-in-helm.sh`. Next section.

## Protect the existing Secrets (manual, once, before the first record-in-helm.sh)

`postgres-credentials`, `elastic-credentials` and `admin-credentials` already exist in your cluster (the Helm install created them).
**Argo CD does not touch them, and nothing in this flow gives it a reason to:**

- `manifests/` contains no Secrets. `render.sh` stops if a render ever contains one.
- Argo CD tracks by annotation (above), so it does not know these Secrets exist and can never show them as "requires pruning".
- The generated Applications have no `resources-finalizer`, and you sync without `--prune`.

**The risk is Helm, in `record-in-helm.sh`.** The chart renders its Secrets only when `secrets:` is in the values, and `values/` must not have it.
So `helm upgrade` would see the live Secrets as removed from the release and **delete them**. The fix is an annotation on the live Secrets,
`helm.sh/resource-policy: keep`, which tells Helm to leave an object alone when it drops out of a release. You add it by hand, once:

```
# 1. the Secrets that belong to the Helm release (the lab: admin-, elastic- and postgres-credentials)
helm get manifest mp -n tsb | yq -N -r 'select(.kind == "Secret") | .metadata.name' | sort -u

# 2. annotate each of them
for s in $(helm get manifest mp -n tsb | yq -N -r 'select(.kind == "Secret") | .metadata.name' | sort -u); do
  kubectl -n tsb annotate secret "$s" helm.sh/resource-policy=keep --overwrite
done

# 3. check: every Secret from step 1 must say keep
kubectl -n tsb get secret -o custom-columns='NAME:.metadata.name,POLICY:.metadata.annotations.helm\.sh/resource-policy'
```

(In the lab this was already done on 2026-12-01, and after the first `record-in-helm.sh` the Secrets are no longer part of Helm's release record, so step 1 prints nothing.
`record-in-helm.sh` checks whatever the current release still holds.)

- The data is not changed. The annotation stays on the Secrets, so a later `helm uninstall mp` would also leave them in place (usually what you want for TSB).
- If a new Secret enters the release later (for example `secrets.ldap` is added), annotate it too. `record-in-helm.sh` stops and names any Secret missing the annotation.
- Tested on 2026-12-01 in the lab with a ConfigMap: an object annotated `keep` by hand after install survives a `helm upgrade` that removes it from the chart, and an unannotated one is deleted.
- Alternative: skip the annotation and give Helm the original `secrets:` block. Make the file outside Git and run the script with `SECRETS_VALUES=<file>` instead of `SECRETS_MODE=keep`.
  Helm then re-applies the Secrets with the same contents (the chart's `lookup()` keeps the existing passwords), so it does write to them.
  ```
  yq 'select(documentIndex == 0) | {"secrets": .secrets}' ../../install-helm-way/onboard-MP/values-mp.yaml > ~/mp-secrets-values.yaml
  chmod 600 ~/mp-secrets-values.yaml
  ```
  (`select(documentIndex == 0)` matters: the lab file ends with a second, empty YAML document that would turn `secrets` into `null`.)

## Switch the live Application to this layout (once)

The lab currently has a hand-made Application `mp` that points at the old flat `manifests/` folder, which no longer exists after you push this layout.
Replace it by the ApplicationSet **before you push**. Argo CD has no automated sync here, so nothing is applied in between.

```
# 0. what runs now must equal environments/lab/active.yaml (the lab is on 1.14.3005)
./verify.sh lab                                  # (it will report the Argo CD path check as failed: that is the old layout)
kubectl -n argocd get applications.argoproj.io mp -o jsonpath='{.metadata.finalizers}'; echo      # must be empty
# 1. delete the old Application. No finalizer: everything it deployed stays.
kubectl -n argocd delete applications.argoproj.io mp
kubectl -n tsb get deploy tsb-operator-management-plane        # still there
# 2. push this layout, then
kubectl -n argocd apply -f mp-upgrade-argoCD-way/argocd/applicationset.yaml
sleep 70; argocd app get mp                      # the ApplicationSet created it again
argocd app diff mp                               # expect only CR changes: replicaCount 1 (lab fix) and the test markers (B1 lists them)
```

(On a cluster that also runs TSB's own `Application` CRD, plain `kubectl get application` means that one. Use `applications.argoproj.io`, as above and as the scripts do.)

Files that moved or went away: `application.yaml` (replaced by the ApplicationSet), the flat `manifests/*.yaml` and `values/mp-values-*.yaml`
(now per environment and version), `mp-customization.yaml` (Visa's Ansible-style file) is no longer used by this folder,
`mp-customization-extra.yaml` -> `customizations/1.14-certissuer.yq`. The Helm-way folder still has its own copies (to be moved later). `record-in-helm.sh` now takes the environment: `<env> <version>`.

## Tests

### A. Local, no cluster (run before every push)

```
./test.sh --quick       # the committed files only, a few seconds
./test.sh               # + downloads the charts: freshness of every committed file, and the safety guards. About 15 seconds
```

`ALL <n> CHECKS PASSED` is the pass. What it checks, and what breaks it:

| Section | Checks | Breaks when |
|---|---|---|
| 1 inputs | `versions.yaml`, every customization file (exists, known type, listed), every environment's files, the ApplicationSet | a bad version name, a `secrets:` key in values, an unquoted version like `1.12` (becomes a number), a customization nobody lists |
| 1b runner | `apply-customization.sh` on small samples: scalar replaced, list appended, maps merged, `.yq`, the `certIssuer` move, and each refusal | the merge semantics change (for example a yq upgrade) |
| 2 freshness | a fresh render equals everything committed | someone edited values, versions or a customization and did not run `./render.sh --all` |
| 3 structure | per environment and version: exactly the 6 objects, no Secret, no Helm hook, operator image tag, chart label, CR name and namespace | a hand edit of `manifests/`, a Secret smuggled in |
| 4 content | per environment and version: the markers are what the table above says, the environment's own env entries are kept (in order), `certIssuer` is right, and **nothing else** in the CR changed; plus golden checks per environment | a customization misbehaves on a real CR shape |
| 5 versions | 1.12.8 -> 1.12.11 changes no CR spec, 1.14.3005 -> 1.14.3012 changes exactly one line, 1.12.11 -> 1.14.3005 changes only `certIssuer` and the markers | a chart change that alters the CR |
| 6 selector | the active version has files, the ApplicationSet path exists, the hop rules refuse and allow the right hops | a typo in `active.yaml`, an edited hop rule |
| 7 guards | a Secret in values, a stale render, a customization of an unknown type or with a key other than `spec`, a customization nobody lists, recording a version Argo CD is not deploying, and recording without a Secrets choice are all refused | a safety stop stops working |

Every guard in section 7 breaks something on purpose in a temporary copy and expects the stop. Deliberate breaks (a changed marker, a dropped customization, an edited manifest)
are caught by sections 2 to 5.

### B. In the lab (Argo CD, the real operator)

Run these in order. After every step run `./verify.sh lab --wait 900` and the **checks below the table**. Stop at the first failure and do not continue.
Keep the output of the first command: the Secret resourceVersions must be the same at the end of every step.

```
./verify.sh lab        # baseline, before anything
kubectl -n tsb get managementplane managementplane -o yaml > cr-before.yaml
```

| Step | Do | Expect |
|---|---|---|
| **B1** adopt the layout | "Switch the live Application" above. Then `argocd app sync mp` | The diff before the sync is in the CR only: `replicaCount: 1` (lab fix), apiServer env `TSB_MIGRATION_RUNTIME_HIERARCHY_BATCH_SIZE` and `TSB_MIGRATION_RUNTIME_CLUSTER_HIERARCHY_BATCH_SIZE=200`, the webUI pod annotation, the envoy Service annotations `customized` and `family=1.14`. After the sync: the apiServer and webUI pods restart (new env and annotation), the second envoy pod is gone, `frontEnvoy` is `INSTALLED`, the CR phase is no longer `FAILED`. `verify.sh` passes. `helm list` is unchanged (`1.14.3005`) |
| **B2** patch upgrade | the 1.14.3012 images are in the registry. Set `version: 1.14.3012`, `./check-hop.sh lab`, push, wait a minute, `argocd app diff mp`, sync, `verify.sh --wait`, then `record-in-helm.sh lab 1.14.3012` | the diff is the version labels, the operator image tag, and **one new line**: the Service annotation `patch: "3012"`. `verify.sh` passes at 1.14.3012. `helm list` shows `managementplane-1.14.3012` (revision +1) |
| **B3** patch rollback | `version: 1.14.3005`, same steps, `record-in-helm.sh lab 1.14.3005` | the diff is the reverse of B2: the `patch` annotation disappears from the CR (check the live Service too: Argo CD does not prune, and the operator may or may not remove it. Report what you see). `verify.sh` passes at 1.14.3005 |
| **B4** rollback to 1.12 | `version: 1.12.11`, same steps. The CR shape changes back | the diff: `defaultIssuer` -> `selfSigned`, `TSB_MIGRATION_RUNTIME_CLUSTER_HIERARCHY_BATCH_SIZE` 200 -> 100, the webUI annotation and Service `family` 1.14 -> 1.12. The 1.12 operator starts, `verify.sh` passes at 1.12.11, and its marker lines say 100 and `1.12`. Postgres is yours to handle |
| **B5** patch hop in 1.12 | `version: 1.12.8`, then back to `1.12.11` | the diff is labels and the operator image, nothing in the CR spec. `verify.sh` passes both times |
| **B6** forward again | `version: 1.14.3012` from 1.12.11 | the full 1.14 diff (family markers, `certIssuer`, `patch`); `verify.sh` passes; `argocd app get mp` stays `Synced` for two minutes (the `certIssuer` rewrite is already in the render) |

What "the marker says" means, after each step (all of it is also printed by `verify.sh`):

```
kubectl -n tsb get managementplane -o jsonpath='{.items[0].spec.components.frontEnvoy.kubeSpec.service.annotations}'; echo   # the CR: always right after a sync
kubectl -n tsb get deploy tsb -o jsonpath='{.spec.template.spec.containers[0].env}' | tr ',' '\n' | grep BATCH_SIZE     # the apiServer pods got it
kubectl -n tsb get deploy web -o jsonpath='{.spec.template.metadata.annotations}'; echo                                  # the webUI pods got it
kubectl -n tsb get svc envoy -o jsonpath='{.metadata.annotations}'; echo                                                 # the Service got it
```

The CR marker is a hard check in `verify.sh`. The last three lines depend on the operator copying the CR's `kubeSpec` into the objects (the Deployment names `tsb` and `web` are taken from `samples/mp1.yaml`; `kubectl -n tsb get deploy` shows the real ones).
They are reported, not required: if one stays empty, tell me, that is a finding about the operator, not a failure of this flow.

Per step, besides `verify.sh` passing:
- `kubectl -n tsb get pods | grep -v Running` shows only completed jobs.
- the three Secrets keep the same `resourceVersion` (the last lines of `verify.sh`).
- `argocd app get mp | grep 'Sync Status'` is still `Synced` after waiting two minutes. If it flips back to `OutOfSync`, the operator rewrites something: send me `argocd app diff mp`.

Negative tests, on a branch (do not merge):

| Test | Do | Expect |
|---|---|---|
| **N1** wrong hop | `version: 1.12.8` while the lab runs 1.14.3005, `./check-hop.sh lab` | `FAIL ... not an allowed hop`, exit 1 |
| **N2** missing folder | `version: 1.14.9999`, push anyway | `check-hop.sh` fails. If pushed, the Application shows a ComparisonError (path does not exist) and nothing is applied |
| **N3** stale render | edit `environments/lab/values.yaml`, do not render, `./test.sh` | `STALE: manifests/ differs from a fresh render`, exit 1 |
| **N4** Secret in values | add `secrets:` to the values, `./render.sh lab 1.14.3005` | it stops with "has a 'secrets:' block" |
| **N5** drift | `kubectl -n tsb scale deploy tsb-operator-management-plane --replicas=0`, then `argocd app get mp --refresh` | `OutOfSync`. `argocd app sync mp` puts it back. (Sync is manual, so Argo CD shows the drift but does not heal it) |

### C. Testing a changed values file (any `environments/<env>/values.yaml`)

Use this every time you change an environment's values: new overlays, resources, env variables, a copy of a live CR. A values file is rendered into
**every** version folder of that environment, so one change reaches 1.12.x and 1.14.x alike. Go from the safest step to the one that touches the cluster.
Stop at the first step that fails.

The lab, for the first four steps, must stay on its current version. Do **not** change `active.yaml` while testing the values.

#### C0. Read the file for things that do not belong (2 minutes)

| Look for | Why |
|---|---|
| an image in an overlay (`...containers.[name:envoy].image`) | it must be `<registry>/<name>:<tag>` and exist in the registry. A missing name (`localhost:5000/1.24.6-...`) is read as a repository without a tag. An older tag than the one the operator uses would also downgrade the component |
| an overlay that patches a list element by name (`env[name:SW_NAMESPACE]`) | the element must already exist in the object. If it does not, the operator cannot apply the patch, logs an error, and **stops reconciling that group** (the same effect as the `Recreate` error in "Rules and traps") |
| `replicas` set to 0 in an overlay (for example `n2ac`) | the component runs no pods. Intended, but `verify.sh` and your expectations must agree |
| internal names (`np-os-01`, host names, DNs, registries) | the file is committed. Replace them with generic names before `git add` |
| `secrets:` | never. `render.sh` stops, but do not rely on it |
| `deployment.strategy.type: Recreate` | refused by `./test.sh`: the operator cannot apply it to an existing Deployment |
| a list that the customizations also append to (`apiServer ... env`) | the customization adds `TSB_MIGRATION_RUNTIME_CLUSTER_HIERARCHY_BATCH_SIZE`; do not add the same name in the values |

```
# the image of an overlay must exist (use your registry and image name):
curl -s localhost:5000/v2/_catalog | tr ',' '\n' | grep -i -E "proxy"
curl -s localhost:5000/v2/<image-name>/tags/list
```

#### C1. Locally, nothing touches the cluster

```
./render.sh <env> --all            # rewrites values/<env>/ and manifests/<env>/ for every version of that environment
./test.sh                          # expect: ALL <n> CHECKS PASSED
git status --short                 # only environments/<env>/values.yaml, values/<env>/ and manifests/<env>/ ...
git diff --stat manifests/<env>/<active version>/
```

What to expect:
- Only `mpcr.yaml` changes in each version folder. The operator Deployment, ClusterRole, ClusterRoleBinding, Service and ServiceAccount stay byte for byte the same.
  If another file changes, the values file contains something that is not a CR spec, or the chart changed: stop and read `git diff`.
- `./test.sh` section 4 reports "nothing outside the customized fields changed" per version, so the values reach the CR as written.
- Review the CR change in one page (the active version of the lab):
  ```
  git diff manifests/lab/1.14.3005/mpcr.yaml
  ```
  Every line must be something you meant to change.

If `./test.sh` fails, the message names the environment, the version and the check. Typical causes: a duplicated env name, an unquoted number where a string is expected,
a value that the customizations now also set.

#### C2. Ask the cluster to validate the CR, without applying it

The operator registers a validating webhook for the `ManagementPlane`. A server-side dry run sends the CR through it and shows what Kubernetes would do:

```
kubectl apply --dry-run=server -f manifests/<env>/<active version>/mpcr.yaml
kubectl diff -f manifests/<env>/<active version>/mpcr.yaml
```

- `... configured (server dry run)` and a `kubectl diff` that matches the C1 `git diff` = good. `kubectl diff` also shows fields the operator added to the live CR by itself (defaults, for example `hpaSpec`);
  those are not your change and Argo CD ignores them.
- An error that names a field (`unknown field`, `invalid`) is a bad value. Fix the values file, go back to C1.
- An error saying the webhook does not support dry run only means this step cannot be used here. Skip it; C3 will show the same errors in the operator log.

#### C3. Apply it at the same version (only the CR changes)

```
git add -A . && git commit -m "<env>: values change" && git push        # push from the machine that has the repo; the Application reads GitHub
sleep 70; argocd app diff mp                                              # must equal the C1 diff of mpcr.yaml, and nothing else
argocd app sync mp --retry-limit 2 --retry-backoff-duration 60s     # no --prune. Retries a failed sync after 1 min (the first CR apply can be rejected by the old operator webhook, see "Rules and traps")
kubectl -n tsb logs deploy/tsb-operator-management-plane -f | grep -i -E "error|invalid|forbidden"     # leave it running in a second terminal
./verify.sh <env> --wait 900
```

- **Before the sync:** save a baseline: `./verify.sh <env> > before.txt` and `kubectl -n tsb get pods -o wide > pods-before.txt`. The Secret `resourceVersion` lines must be identical after.
- **What restarts:** every component whose overlay or env changed gets a new pod: for example envoy (image overlay), apiServer (args, env), oap (env), xcp. A component whose `replicas` you set to 0 loses its pods.
  On a single node the rollout order matters: with `maxSurge: 0, maxUnavailable: 1` (the lab values) the old pod stops first.
- **Pass:** `verify.sh` prints `VERIFY PASSED`, every pod is Running or Completed, and the operator log shows no new `error`, `invalid` or `Forbidden` line after the sync.
- **A line like `Deployment.apps "<name>" is invalid` or `failed to update Deployment`** means one overlay or strategy did not apply, and the operator **stopped reconciling the group it belongs to**
  (other components then stay on the old version). Stop here, copy the log line, and go to "If it goes wrong" (C5).
- Components with `replicaCount: 1` in the values and an HPA in the cluster: the HPA wins over `replicaCount` (live: `DESIRED 2`). `kubectl -n tsb get hpa` must show the min and max you set under `hpaSpec`.
- The lab's `helm list` is not updated by this step. Run `SECRETS_MODE=keep ./record-in-helm.sh <env> <version>` once `verify.sh` passes (Helm gets the same values, revision +1).

#### C4. Roll the new values through the versions

The values now sit in every version folder. Check that they work across the whole upgrade and rollback path, one hop at a time, each with the procedure in section B
(edit `active.yaml`, `./check-hop.sh <env>`, push, `argocd app diff mp`, sync, `verify.sh --wait`, `record-in-helm.sh`):

| Hop | Extra checks for the values |
|---|---|
| to the patch version (for example 1.14.3005 -> 1.14.3012) | the diff is labels, the operator image and the version markers only. The values part of the CR must **not** change: if it does, a customization applies to one version only |
| back to the first version | the diff is the reverse. The values part of the CR is unchanged |
| down to 1.12.x | the 1.12 operator must accept every field of your values (it is older). Watch the operator log. `certIssuer` goes back to `selfSigned`. Anything 1.14 only in your values (a field added in 1.14) shows up here as `unknown field` or as a component that does not start |
| forward again to 1.14.x | everything comes back, and `argocd app get mp` stays `Synced` for two minutes |

After **each** hop, look at what the operator **left behind**. Argo CD does not prune, and the operator adds to some objects and never removes:

```
kubectl -n tsb get svc envoy -o jsonpath='{.metadata.annotations}'; echo                 # annotations of an older version still there? (seen: patch=3012 stayed after a rollback)
kubectl -n tsb get deploy -o custom-columns=NAME:.metadata.name,IMAGE:.spec.template.spec.containers[0].image,REPLICAS:.spec.replicas
kubectl -n tsb get hpa
```

A Deployment is rebuilt completely by the operator at each reconcile, so an overlay that is gone from the CR disappears from it. A Service annotation, an HPA or a ConfigMap that
the operator patches may keep an old value. Write down every leftover you find: it will exist in a real rollback too.

#### C5. If it goes wrong

| Symptom | Do |
|---|---|
| `test.sh` or `render.sh` fails (C1) | nothing reached Git: fix the values and render again |
| `argocd app diff mp` shows more than the C1 diff | do not sync. The live CR differs from what you rendered: compare `kubectl diff` (C2) with `git diff` |
| the operator logs `invalid` or `Forbidden` for a Deployment after the sync | `git revert <commit>`, push, `argocd app sync mp`. The operator resumes with the previous CR. Fix the field in the values file, test again from C1 |
| a component is stuck `IN_PROGRESS` or a pod Pending | `kubectl -n tsb describe pod <pod>` (scheduling: single node, anti-affinity) and the operator log. Do not delete pods by hand before you read them |
| the lab is half upgraded (some components on the old version) | the operator is stalled by one failing apply. The log line names the object. Revert the values commit and sync; it continues |
| an image pull error after an image overlay | the image is missing from the registry or misspelled: `kubectl -n tsb describe pod <pod> \| grep -i image`. Revert, correct the overlay (C0), retest |
| `helm list` shows another version than Argo CD | run `record-in-helm.sh <env> <version>` after `verify.sh` passes. It is only a record |

The previous values are always in Git: `git revert` of the commit and one sync returns the lab to what it ran before. That is the whole rollback of a values change.

### D. Switch versions and values together (lab test run, manual)

Two values variants live next to the lab's `values.yaml`: `values-og.yaml` (plain lab) and `values-test.yaml` (overlays, gitops, n2ac, xcp, envoy image).
`values.yaml` is what gets rendered, so it must be a copy of one variant. Edit the variant files, never `values.yaml` (`./test.sh` fails if `values.yaml` matches no variant).

Run from `mp-upgrade-argoCD-way/`. Before iteration 1, save a baseline:
```
./verify.sh lab > baseline.txt
kubectl -n tsb get pods -o wide > pods-baseline.txt
kubectl -n tsb get svc envoy -o jsonpath='{.metadata.annotations}'; echo
```

**Every iteration** (`<variant>` = `og` or `test`, `<version>` from the table; skip a line when the table says "only version" or "only values"):
```
# 1. values (skip if only the version changes)
cp environments/lab/values-<variant>.yaml environments/lab/values.yaml
./render.sh lab --all

# 2. version (skip if only the values change)
vi environments/lab/active.yaml                  # version: <version>

# 3. check, commit, push
./check-hop.sh lab                               # is the hop allowed?
./test.sh --quick                                # ALL ... CHECKS PASSED
git add -A . && git commit -m "lab: <version> <variant>" && git push      # commit every step: check-hop compares with the last commit

# 4. look at what will change, then apply
sleep 70; argocd app diff mp                     # compare with "Expect" below
argocd app sync mp --retry-limit 2 --retry-backoff-duration 60s

# 5. verify
./verify.sh lab --wait 900
SECRETS_MODE=keep ./record-in-helm.sh lab <version>
./verify.sh lab
kubectl -n tsb logs deploy/tsb-operator-management-plane --since=15m | grep -i -E "error|invalid|forbidden"     # must print nothing
```
If `check-hop.sh` refuses, undo with `git checkout -- environments/lab values manifests`.

**Pass:** `VERIFY PASSED` twice, no operator error line, Secret `resourceVersion` lines unchanged from the baseline, `helm list -n tsb` shows the version.
**Stop at the first failure.** Keep the `argocd app diff`, the `verify.sh` output and the operator log lines. Do not delete pods by hand.

| # | version, variant | Changes | Expect in `argocd app diff mp` |
|---|---|---|---|
| 1 | `1.14.3005`, `og` | values only | CR only: the `test` overlays, gitops, n2ac, xcp, `teamSyncSchedule` **removed** (if the lab ran `test`); nothing else |
| 2 | `1.14.3005`, `test` | values only | the reverse: all of them **added**. `verify` info: envoy image `proxyv2:1.24.6-...`, n2ac replicas 0, tsb arg `max-grpc-stream-msg-size` |
| 3 | `1.14.3012`, `test` | version only | labels, operator image, one new Service annotation `patch=3012`. No values change |
| 4 | `1.14.3005`, `og` | both | operator image and labels back, `patch` gone from the CR, the `test` overlays removed |
| 5 | `1.14.3012`, `og` | version only | labels, operator image, `patch=3012` |
| 6 | `1.12.11`, `test` | both (family rollback) | `defaultIssuer` -> `selfSigned`, family markers 1.14 -> 1.12 (batch size 200 -> 100), operator image, overlays added |
| 7 | `1.12.11`, `og` | values only | overlays removed, nothing else |
| 8 | `1.12.8`, `og` | version only | labels and operator image only |
| 9 | `1.12.8`, `test` | values only | overlays added, nothing else |
| 10 | `1.12.11`, `test` | version only | labels and operator image only |
| 11 | `1.14.3005`, `test` | forward | `selfSigned` -> `defaultIssuer`, family markers 1.12 -> 1.14, operator image |
| 12 | `1.14.3012`, `og` | both | operator image, `patch=3012`, overlays removed |
| 13 | `1.14.3005`, `og` | version only (end state = start of 1) | the reverse of 12 |

Hops are limited by `versions.yaml`: 1.14.3005 can only be entered from 1.12.11 or 1.14.3012, so 1.12.8 goes through 1.12.11 (iteration 10). `check-hop.sh` stops a forbidden hop.

**Extra checks, only after these iterations**
- after 1, 4, 7, 12, 13 (overlays removed): `kubectl -n tsb get deploy envoy n2ac -o custom-columns=NAME:.metadata.name,IMAGE:.spec.template.spec.containers[0].image,REPLICAS:.spec.replicas` must show the **default** envoy image and n2ac replicas 1. If an overlay value stayed, write it down (leftover).
- after 2, 6, 9, 11 (overlays added): the envoy image is `proxyv2:1.24.6-...`, n2ac replicas 0, `kubectl -n tsb get hpa` shows min 1 max 1.
- after 3, 5, 12: `kubectl -n tsb get svc envoy -o jsonpath='{.metadata.annotations}'` has `patch=3012`. After 4, 7, 13 the CR no longer has it; the Service may keep it (known, note it).
- after 6 to 10 (1.12.x): the operator log must have no `unknown field`. A field that 1.12 does not know shows up here.
- after 13: `diff baseline.txt <(./verify.sh lab)` shows only timestamps and pod names. Same images, same Secret versions.

## Rollback

Rolling back is the same operation as upgrading: set `version:` in `active.yaml` to an older version the hop rules allow, push, sync,
`verify.sh`, `record-in-helm.sh`. Everything it applies was rendered and reviewed ahead of time.

- **Not yet synced:** `git revert` the `active.yaml` commit. Nothing in the cluster moved.
- **Synced:** set the older version, as above. Do not use `--prune`. If something is marked "requires pruning", prune that one object only:
  `argocd app sync mp --resource <group>:<kind>:<name> --prune`.
- **A bad version is pushed:** revert the commit; the ApplicationSet follows within a minute; sync.
- **Data:** the database is not part of this flow. A 1.14 MP may already have migrated it (the `bridge-migration` container). Restoring Postgres is yours to do.
  You reported that a lab downgrade from 1.14 to 1.12.x was fine without restoring the database. B4 repeats it on purpose.

## Rules and traps

- The first sync of a version change can fail on the ManagementPlane: Argo CD applies the operator Deployment and the CR in the same second, so the OLD operator's webhook may validate the new CR (seen at 1.12.11 to 1.14.3005: "invalid CertIssuer.Issuer: value is required"). A second sync after the new operator is ready passes. `--retry-limit 2 --retry-backoff-duration 60s` does that automatically. Lab only: the iamServer, mpc, collector, oap and xcp components also carry the RollingUpdate maxSurge 0 strategy, or their new pods stay Pending on the single node.
- `helm list` is a record that **you** update with `record-in-helm.sh <env> <version>`. The truth is the image tags in the cluster (`./verify.sh`).
- `record-in-helm.sh` refuses unless `active.yaml` already says that version, the Application is Synced and Healthy, the live operator is that version,
  and every Secret of the current release is annotated `keep` (or given in `SECRETS_VALUES`). A real `helm upgrade --no-hooks --take-ownership` follows with the same values Argo CD used.
- Never put `secrets:` in `environments/*/values.yaml` or Secrets in `manifests/`. `render.sh` stops if either appears.
- A one-line change starts an upgrade, and syncing stays manual. Put `environments/*/active.yaml` and `versions.yaml` under review (CODEOWNERS or branch protection).
- `check-hop.sh` and `./test.sh` guard your commit, not the cluster. They are meant for CI as well. The hop matrix in `versions.yaml` is what you confirmed; edit it when the support matrix changes.
- Never delete the ApplicationSet or an Application with a cascading delete, and never add `resources-finalizer.argocd.argoproj.io`. The ApplicationSet has
  `preserveResourcesOnDeletion`, so deleting it keeps what it deployed.
- Do not enable `ServerSideApply`. Helm and Argo CD write the same objects.
- CRDs: Argo CD does not apply them here. They are identical in all four versions today (`render.sh` says so). If it reports a difference, apply the target's
  `crds/<version>/` first: `kubectl apply --server-side -f crds/<version>/`.
- A render depends on the chart repo. `CHART_REPO` points at your mirror when the machine cannot reach `charts.dl.tetrate.io`.
- Renders are identical with Helm 3 and Helm 4 (trailing blank lines are stripped), so any machine can run `render.sh`.
- `apply-customization.sh` stops on a customization it does not understand (unknown type, a key other than `spec`, `secrets:`), instead of skipping it. A list in a customization is **appended**: do not repeat an entry the environment already has.
- In the lab, the `kind` node is a single node: a required pod anti-affinity makes any second replica Pending, and a default rolling update (new pod first) deadlocks.
  The lab values therefore set `strategy: {type: RollingUpdate, rollingUpdate: {maxSurge: 0, maxUnavailable: 1}}` on apiServer, webUI and frontEnvoy, and pin the frontEnvoy
  HPA (`hpaSpec.minReplicas: 1, maxReplicas: 1`), because the operator's HPA has `minReplicas: 2` and overrides `replicaCount`. **Never set `strategy.type: Recreate`**:
  the live Deployments already carry rollingUpdate settings and the API server rejects the merge ("rollingUpdate: Forbidden"), which stalled the whole reconcile at a downgrade (`./test.sh` refuses it).
  That is a lab limit, not a TSB problem.
- **A rollback does not undo additive changes** on objects the operator patches rather than rebuilds. Seen in the lab: the Service annotation `patch=3012` stayed on the envoy Service after the CR
  went back to 1.14.3005. Deployments are rebuilt (overlays disappear); Service annotations, HPAs and similar may keep a leftover. After a rollback, look for leftovers (section C4).
- **One failing apply in the operator log stops the reconcile of its group.** Components in that group then stay on the old version while the CR already says the new one. After every sync, read
  `kubectl -n tsb logs deploy/tsb-operator-management-plane | grep -i -E "error|invalid|forbidden"`.
  can deadlock (the new pod cannot schedule while the old one runs). That is a lab limit, not a TSB problem.

## Not verified

Everything in `test.sh` runs locally, against the real charts for 1.12.8, 1.12.11, 1.14.3005 and 1.14.3012. **Nothing in section B has been run yet.** In particular:
- the ApplicationSet fields `requeueAfterSeconds`, `preserveResourcesOnDeletion` and `goTemplate` were written for Argo CD 2.5+ but not tried on your Argo CD;
- `verify.sh` was tried only against stubbed `kubectl` and `helm` output. It treats any phase except `FAILED` as good, because the healthy phase name was never seen;
- section C (testing a changed values file) was written from what the lab showed, but its steps C2 (server-side dry run through the operator's webhook) and C4 (leftovers after each hop) have not been run;
- you said the 1.14.3012 images are synced; the 1.12.8 component images are unchecked (`verify.sh` shows the tags in use);
- whether the operator rewrites other fields of the CR in 1.14.3012 is unknown. The `certIssuer` rewrite was found on 1.14.3005 by watching the live CR;
- whether the 1.12.x operators accept `podAnnotations`, `env` and Service `annotations` (the fields exist in the API version of that era, the operators themselves were not run), and whether the operator copies the markers into the Deployments and the Service;
- whether the operator removes a marker from the live objects on a rollback (B3 asks you to look). Argo CD would not remove it: no prune;
- the Helm-way folder still uses Visa's Ansible-style `mp-customization.yaml` and its own copy of the old runner; moving it to this format is left for later;
- from the Tetrate docs: the 1.14 reference is at `/refs/install` (no `1.14.x` URL). The details of `certIssuer` and `telemetryStore.elastic` could not be read verbatim there,
  so the `certIssuer` rule rests on the live cluster, not on the docs.

# MP fresh install with Argo CD (TSB 1.14.3005)

Cluster: `in-cluster` (this is the MP cluster, CP will be on the same cluster)

Preflight (`preflight/check/`): one Job that checks the rules (versions, settings) and tests every item live:
images in the local registry, Vault (logins, signing), cert-manager, the PKI issuers, External Secrets Operator, Postgres, Elasticsearch.

## Files
- `SETUP.md`: manual setup (kind, Postgres, ES, Argo CD, registry, Vault).
- `PREFLIGHT.md`: cert-manager, ESO, PKI issuers, image-sync, the check, installed by Argo CD in waves from one root Application (`preflight/prereqs/`).
- `install/`: everything for the MP install: `INSTALL-MP.md` (the steps), render scripts, values, rendered manifests (with the CRD), the ExternalSecrets of the MP and the `mp` Application (manual sync).
- `root-application.yaml`: the one Application to apply for the preflight. It installs the prerequisites, the MP Secrets and the check in sync waves, and stops there.
- `postflight/`: the check of the running MP. A CronJob runs it every hour, and a sync runs it at once (`install/INSTALL-MP.md`, section 5).
- Upgrade: not in this folder. `../mp-upgrade-argoCD-way/UPGRADE-MP.md` (checks, backups, the steps).
- `../cp-install-argoCD-way/`: the Control Plane (cluster registration and key, CP values). It needs the MP INSTALLED and the prerequisites of `PREFLIGHT.md`.
- `ROTATION.md`: how to rotate everything in Vault (passwords, certificates, X, Y, R, the reviewer token).

The preflight Job fails (and the Argo CD sync with it) on any FAIL. A WARN does not fail it. Render, test and the sync of the MP are manual. The preflight is automatic.

Rendering: `manifests/` and `values/` are generated and committed. After any change to a `values.yaml`, `versions.yaml`, a customization or a chart version, run `install/render.sh --all`, then `install/test.sh`, read `git diff`, commit and push. Argo CD applies only what is in Git. Do not edit the generated files by hand.

## Names
The MP and the CP can run in the same cluster, so every name says which one it belongs to. Shared things have no prefix.

| What | MP | CP | Shared |
|---|---|---|---|
| Namespace (preflight) | `mp-preflight` | `cp-preflight` | `image-sync`, `cert-manager`, `external-secrets` |
| Namespace (postflight) | `mp-postflight` | `cp-postflight` | |
| Namespace (the product) | `tsb` | `istio-system` | |
| Applications | `mp-secrets`, `mp-preflight`, `mp`, `mp-postflight` | `cp-preflight`, `cp`, `cp-postflight` | `prereqs-root`, `cert-manager`, `external-secrets`, `pki`, `prereqs-image-sync` |
| AppProject | `mp-install-prereqs` (the shared Applications and `mp`) | `cp-install` (`cp`) | |

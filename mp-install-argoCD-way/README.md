# MP fresh install with Argo CD (TSB 1.14.3005)

Cluster: `in-cluster` (this is the MP cluster).

Preflight (`preflight/check/`): one Job that checks the rules (versions, settings) and tests every item live:
images in the local registry, Vault (logins, signing), cert-manager, the PKI issuers, External Secrets Operator, Postgres, Elasticsearch.

## Files
- `SETUP.md`: manual setup (kind, Postgres, ES, Argo CD, registry, Vault).
- `PREFLIGHT.md`: cert-manager, ESO, PKI issuers, image-sync, the check, installed by Argo CD in waves from one root Application (`preflight/prereqs/`).
- `install/`: everything for the MP install: `INSTALL-MP.md` (the steps), render scripts, values, rendered manifests (with the CRD), the ExternalSecrets of the MP and the `mp` Application (manual sync).
- `root-application.yaml`: the one Application to apply for the preflight. It installs the prerequisites, the MP Secrets and the check in sync waves, and stops there.
- `postflight/`: the check of the running MP. A CronJob runs it every hour, and a sync runs it at once (`install/INSTALL-MP.md`, section 5).
- `ROTATION.md`: how to rotate everything in Vault (passwords, certificates, X, Y, R, the reviewer token).
- `PLAN.md`: the plan.

The preflight Job fails (and the Argo CD sync with it) on any FAIL. A WARN does not fail it. Render, test and the sync of the MP are manual. The preflight is automatic.

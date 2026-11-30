# helm-argo-test

A small lab to see whether `helm install` and `helm upgrade` stay clean when Argo CD takes over. Nothing here is TSB.
Use the `default` AppProject. Manual sync (no automated policy) everywhere.

| Test | File | Shows |
|---|---|---|
| A | `apps/podinfo-a.yaml` | Argo CD installs and upgrades a chart from scratch |
| B | `apps/podinfo-b.yaml` | Helm installs, Argo CD adopts it, then upgrades (the MP situation) |
| C | `apps/lookup-demo.yaml` + `lookup-demo/` | the `lookup()` Secret trap, and the fix |

Chart versions used: podinfo 6.16.0 (OLD) and 6.17.0 (NEW).

## Test A
    kubectl -n argocd apply -f apps/podinfo-a.yaml
    argocd app sync podinfo-a                     # expect Healthy, 2 pods
    argocd app set podinfo-a --revision 6.17.0    # or edit targetRevision
    argocd app diff podinfo-a                     # expect image tag and chart label only
    argocd app sync podinfo-a                     # rolling update
    argocd app set podinfo-a --revision 6.16.0 && argocd app sync podinfo-a   # rollback = revert

## Test B
    helm install podinfo-b podinfo/podinfo --version 6.16.0 -n podinfo-b --create-namespace --set replicaCount=2
    kubectl -n argocd apply -f apps/podinfo-b.yaml
    argocd app diff podinfo-b                     # BEFORE syncing: expect empty or labels/annotations only
    kubectl -n podinfo-b get pods                 # note names and ages
    argocd app sync podinfo-b                     # expect no pod restart
    argocd app set podinfo-b --revision 6.17.0 && argocd app sync podinfo-b
    helm ls -n podinfo-b                          # expect still 6.16.0, revision 1 (Helm is no longer the truth)
    kubectl -n podinfo-b get secret               # the old sh.helm.release.v1 Secret is still there

## Test C (lookup trap)
Needs these files pushed to Git (`main`), because the chart is read from Git.

C1, the trap:

    helm install lookup-demo ./lookup-demo -n lookup-demo --create-namespace
    kubectl -n lookup-demo get secret demo-credentials -o jsonpath='{.data.password}' | base64 -d; echo   # note it
    kubectl -n argocd apply -f apps/lookup-demo.yaml
    argocd app diff lookup-demo                   # expect a Secret diff (lookup returns nothing under helm template)
    argocd app sync lookup-demo
    kubectl -n lookup-demo get secret demo-credentials -o jsonpath='{.data.password}' | base64 -d; echo   # CHANGED?

C2, the fix: uncomment `valuesObject: secret: create: false` in `apps/lookup-demo.yaml`, push, re-apply, and run
`argocd app diff lookup-demo`. The Secret is no longer in the diff, and the existing one is kept.
(With `create: false` the Secret in the cluster is not tracked by Argo CD. In TSB it is pre-created by External Secrets.)

Cleanup:

    kubectl -n argocd delete app podinfo-a podinfo-b lookup-demo --cascade=foreground   # lab only. Never do this on the MP.
    helm uninstall podinfo-b -n podinfo-b; helm uninstall lookup-demo -n lookup-demo
    kubectl delete ns podinfo-a podinfo-b lookup-demo

#!/usr/bin/env bash
# Flattens the TSB managementplane Helm chart into plain YAML for Argo CD.
#
#   ./render.sh <chart-version>          e.g.  ./render.sh 1.14.3005
#
# What it does
#   1. values/mp-values-base.yaml  ->  values/mp-values-<version>.yaml
#      For 1.14.x the tasks of mp-customization.yaml (Visa's) and then mp-customization-extra.yaml are applied on the way.
#      Older versions get the base file as is.
#   2. helm template (release "mp", namespace "tsb", no hooks, no CRDs, no Secrets) -> manifests/
#   3. stops if the chart's crds/ changed since the last render (Argo CD does not manage CRDs here)
#
# Argo CD then applies manifests/. The change is reviewed as a normal Git diff of manifests/ and values/.
# To roll back, run it again with the old version (or git revert the commit).
#
# Variables (all optional)
#   CHART_REPO                  default https://charts.dl.tetrate.io/public/helm/charts/ (use your mirror if air-gapped)
#   RELEASE / NAMESPACE         default mp / tsb (must match the Helm release that exists in the cluster)
#   OPENSEARCH_INSTANCE, OPENSEARCH_MTLS_CLIENT_CN   passed to apply-customization.sh
#   ACCEPT_CRD_CHANGE=1         continue although the chart's CRDs changed
set -euo pipefail

VERSION=${1:?usage: $0 <chart-version>}
CHART=managementplane
CHART_REPO=${CHART_REPO:-https://charts.dl.tetrate.io/public/helm/charts/}
RELEASE=${RELEASE:-mp}
NAMESPACE=${NAMESPACE:-tsb}
cd "$(dirname "$0")"

for t in helm yq python3; do command -v "$t" >/dev/null || { echo "missing tool: $t" >&2; exit 1; }; done
[ -f values/mp-values-base.yaml ] || { echo "values/mp-values-base.yaml is missing" >&2; exit 1; }
if yq -e '.secrets' values/mp-values-base.yaml >/dev/null 2>&1; then
  echo "values/mp-values-base.yaml has a 'secrets:' block. Secrets must never be in Git or in the Argo CD render." >&2
  exit 1
fi

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

# 1. values
VALUES=values/mp-values-$VERSION.yaml
cp values/mp-values-base.yaml "$VALUES"
case "$VERSION" in
  1.14.*) ./apply-customization.sh mp-customization.yaml "$VALUES"
          ./apply-customization.sh mp-customization-extra.yaml "$VALUES" ;;
  *)      echo "no customization for $VERSION (it applies to 1.14.x only)" ;;
esac

# 2. render
helm template "$RELEASE" "$CHART" --repo "$CHART_REPO" --version "$VERSION" --namespace "$NAMESPACE" \
  -f "$VALUES" --no-hooks --output-dir "$WORK/out" >/dev/null
SRC="$WORK/out/$CHART/templates"
[ -d "$SRC" ] || { echo "helm template produced nothing" >&2; exit 1; }

if grep -l '^kind: Secret' -r "$SRC" >/dev/null 2>&1; then
  echo "the render contains a Secret. Helm's lookup() does not work here, so it would overwrite the real one:" >&2
  grep -l '^kind: Secret' -r "$SRC" >&2
  exit 1
fi

# 3. CRDs
helm pull "$CHART" --repo "$CHART_REPO" --version "$VERSION" --untar --untardir "$WORK/chart" >/dev/null
if command -v sha256sum >/dev/null; then SHA=sha256sum; elif command -v shasum >/dev/null; then SHA="shasum -a 256"; else echo "missing tool: sha256sum or shasum" >&2; exit 1; fi
CRD_SUM=$(find "$WORK/chart/$CHART/crds" -type f | sort | xargs cat | $SHA | cut -d' ' -f1)
if [ -f manifests/.crds.sha256 ] && [ "$(cat manifests/.crds.sha256)" != "$CRD_SUM" ]; then
  mkdir -p "crds-$VERSION"
  cp "$WORK/chart/$CHART/crds/"* "crds-$VERSION/"
  echo "WARNING: the chart's CRDs changed. Copied to crds-$VERSION/. Apply them before the sync:" >&2
  echo "         kubectl apply --server-side -f crds-$VERSION/" >&2
  [ "${ACCEPT_CRD_CHANGE:-}" = "1" ] || { echo "stopping. Re-run with ACCEPT_CRD_CHANGE=1 once that is handled." >&2; exit 1; }
fi

# write manifests/
mkdir -p manifests
find manifests -mindepth 1 -maxdepth 1 -exec rm -rf {} +
cp -R "$SRC/." manifests/
# Helm 3 and Helm 4 differ in trailing blank lines. Strip them so the same input gives the same files on every machine.
for f in manifests/*.yaml; do
  awk '{ a[NR] = $0 } END { n = NR; while (n > 0 && a[n] == "") n--; for (i = 1; i <= n; i++) print a[i] }' "$f" > "$f.tmp"
  mv "$f.tmp" "$f"
done
echo "$CRD_SUM" > manifests/.crds.sha256
echo "$VERSION" > manifests/CHART_VERSION

echo
echo "rendered $CHART $VERSION as release $RELEASE in namespace $NAMESPACE -> manifests/"
for f in manifests/*.yaml; do
  yq -r '"  " + .kind + "/" + .metadata.name' "$f"
done
echo "images:"
grep -rhoE 'image: .*' manifests | sort -u | sed 's/^/  /'
echo
echo "values used: $VALUES"
echo "next: review 'git diff', commit, push, then sync the Argo CD Application (see README.md)"

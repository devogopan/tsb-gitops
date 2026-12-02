#!/usr/bin/env bash
# Applies the tasks of a customization file to a values file.
#
#   ./apply-customization.sh <customization.yaml> <values-file> [vars.yaml]
#
# A customization file is an Ansible task list (Visa's format). Each task is a `yq eval ... -i {{ mp_cr_file }}` command that
# edits the ManagementPlane CR. In this repo the CR is the top-level `spec:` of the Helm values file, so the same yq paths work on
# the values file, and `mp_cr_file` is simply that file.
#
# Variables used by the tasks (Ansible variable names, for example opensearch_instance) come from the optional vars.yaml,
# a flat YAML map. A variable that is missing or empty counts as "not defined": the tasks whose `when` needs it are skipped.
# The environment variables OPENSEARCH_INSTANCE and OPENSEARCH_MTLS_CLIENT_CN, when set, override opensearch_instance and
# opensearch_mtls_client_cn.
#
# Only the Ansible/Jinja constructs that appear in these files are understood. Anything else stops the script, so a change in
# a customization file can never be silently ignored.
set -euo pipefail

[ $# -ge 2 ] && [ $# -le 3 ] || { echo "usage: $0 <customization.yaml> <values-file> [vars.yaml]" >&2; exit 2; }
CUSTOM=$1
VALUES=$2
VARS=${3:-}
for t in yq python3; do command -v "$t" >/dev/null || { echo "missing tool: $t" >&2; exit 1; }; done
[ -f "$CUSTOM" ] || { echo "no such file: $CUSTOM" >&2; exit 1; }
[ -f "$VALUES" ] || { echo "no such file: $VALUES" >&2; exit 1; }
[ -z "$VARS" ] || [ -f "$VARS" ] || { echo "no such file: $VARS" >&2; exit 1; }
[ "$(yq 'documentIndex' "$VALUES" | sort -u | wc -l | tr -d ' ')" = "1" ] || {
  echo "$VALUES has more than one YAML document; yq would edit each of them" >&2; exit 1; }

TASKS_JSON=$(yq -o=json '.' "$CUSTOM")
VARS_JSON='{}'
[ -z "$VARS" ] || VARS_JSON=$(yq -o=json '. // {}' "$VARS")
export TASKS_JSON VARS_JSON VALUES
python3 -I - <<'PY'
import json, os, re, subprocess, sys

tasks = json.loads(os.environ["TASKS_JSON"])
values = os.environ["VALUES"]
raw = json.loads(os.environ["VARS_JSON"])
if not isinstance(raw, dict):
    sys.exit("the vars file must be a flat YAML map")
variables = {}
for k, v in raw.items():
    if isinstance(v, (dict, list)):
        sys.exit("variable %s must be a plain value, not a map or list" % k)
    variables[k] = "" if v is None else str(v).strip()
for env_name, key in (("OPENSEARCH_INSTANCE", "opensearch_instance"),
                      ("OPENSEARCH_MTLS_CLIENT_CN", "opensearch_mtls_client_cn")):
    if os.environ.get(env_name, "").strip():
        variables[key] = os.environ[env_name].strip()
SAFE = re.compile(r"^[A-Za-z0-9._:-]+$")
for k, v in variables.items():
    if v and not SAFE.match(v):
        sys.exit("value of %s has characters that are not allowed: %r" % (k, v))

def defined(name):
    return variables.get(name, "") != ""

def when_ok(expr):
    if expr is None:
        return True
    m = re.fullmatch(r"(\w+) is defined and \1 \| trim != ''", expr.strip())
    if not m:
        sys.exit("unsupported 'when' expression: %r" % expr)
    return defined(m.group(1))

def render(text):
    def sub(m):
        e = m.group(1).strip()
        if e == "mp_cr_file":
            return "'" + values + "'"
        if re.fullmatch(r"\w+", e):
            if not defined(e):
                sys.exit("variable %s is used but not defined" % e)
            return variables[e]
        s = re.fullmatch(r'(\w+)\.split\(":"\)\[(\d)\]', e)
        if s:
            if not defined(s.group(1)):
                sys.exit("variable %s is used but not defined" % s.group(1))
            parts = variables[s.group(1)].split(":")
            i = int(s.group(2))
            if i >= len(parts):
                sys.exit("%s needs host:port, got %r" % (s.group(1), variables[s.group(1)]))
            return parts[i]
        sys.exit("unsupported expression {{ %s }}" % e)
    return re.sub(r"\{\{(.*?)\}\}", sub, text)

applied = skipped = 0
for t in tasks:
    if not isinstance(t, dict) or "shell" not in t or "name" not in t:
        sys.exit("unsupported task (needs name and shell): %r" % (t,))
    unknown = set(t) - {"name", "shell", "when"}
    if unknown:
        sys.exit("unsupported task keys %s in %r" % (sorted(unknown), t["name"]))
    if not when_ok(t.get("when")):
        print("skip   %s" % t["name"].split("{{")[0].strip())
        skipped += 1
        continue
    print("apply  %s" % render(t["name"]))
    r = subprocess.run(["bash", "-euo", "pipefail", "-c", render(t["shell"])])
    if r.returncode != 0:
        sys.exit("task failed: %s" % t["name"])
    applied += 1
print("customization: %d applied, %d skipped" % (applied, skipped))
PY

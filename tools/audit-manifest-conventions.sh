#!/usr/bin/env bash
# Assert the container conventions in AGENTS.md against the rendered manifests:
# no cpu limits, memory request == limit on every main container, and every
# probe timeoutSeconds >= 5 (the 1s default crashloops on the pis).
#
# Scope: pod templates in `kubectl kustomize apps` and `... infrastructure`.
# Not covered: HelmRelease charts (not rendered here), the EnvoyProxy data plane
# (a CR, and an exemption anyway), init containers' memory (transient; they never
# set the pod's working set). metallb-system is the vendored upstream manifest.
#
# Usage:  tools/audit-manifest-conventions.sh   (run from the repo root)
# Exit:   0 all good, 1 drift found, 2 could not audit
set -uo pipefail

command -v kubectl >/dev/null || { echo "kubectl not found" >&2; exit 2; }

RENDERED=""
for dir in apps infrastructure; do
  out=$(kubectl kustomize "$dir" 2>&1) || {
    echo "kustomize build failed for $dir:" >&2; echo "$out" >&2; exit 2; }
  RENDERED+=$'\n---\n'"$out"
done

# heredoc into a var, not into stdin -- stdin carries the rendered manifests
PYSRC=$(cat <<'PY'
import sys
try:
    import yaml
except ImportError:
    print("  PyYAML not installed"); sys.exit(2)

MIN_TIMEOUT = 5
SKIP_NAMESPACES = {"metallb-system"}  # vendored upstream, patched only where noted there
# burst ceilings, not working sets -- each is named in AGENTS.md with its reason
MEM_EXEMPT = {("media", "prowlarr", "flaresolverr")}

rc = 0
checked = 0

def fail(msg):
    global rc
    print(f"  FAIL {msg}")
    rc = 1

def pod_spec(d):
    k, spec = d.get("kind"), d.get("spec") or {}
    if k == "CronJob":
        return spec.get("jobTemplate", {}).get("spec", {}).get("template", {}).get("spec")
    if k in ("Deployment", "StatefulSet", "DaemonSet", "Job", "ReplicaSet"):
        return spec.get("template", {}).get("spec")
    if k == "Pod":
        return spec
    return None

for d in yaml.safe_load_all(sys.stdin):
    if not d:
        continue
    pod = pod_spec(d)
    if not pod:
        continue
    md = d["metadata"]
    ns, name = md.get("namespace", "-"), md["name"]
    if ns in SKIP_NAMESPACES:
        continue
    for init, c in [(True, c) for c in pod.get("initContainers") or []] + \
                   [(False, c) for c in pod.get("containers") or []]:
        checked += 1
        where = f"{d['kind']} {ns}/{name} {c['name']}"
        res = c.get("resources") or {}
        req, lim = res.get("requests") or {}, res.get("limits") or {}

        # cfs quota throttles even on idle cpus
        if "cpu" in lim:
            fail(f"{where}: limits.cpu {lim['cpu']}, convention is none")

        # req == lim alone sets the oom protection
        if not init and (ns, name, c["name"]) not in MEM_EXEMPT:
            if not req.get("memory") or not lim.get("memory"):
                fail(f"{where}: memory request/limit unset ({req.get('memory')}/{lim.get('memory')})")
            elif str(req["memory"]) != str(lim["memory"]):
                fail(f"{where}: memory request {req['memory']} != limit {lim['memory']}")

        for p in ("startupProbe", "livenessProbe", "readinessProbe"):
            probe = c.get(p)
            if probe is None:
                continue
            t = probe.get("timeoutSeconds", 1)
            if t < MIN_TIMEOUT:
                src = "" if "timeoutSeconds" in probe else " (unset, k8s default)"
                fail(f"{where}: {p} timeoutSeconds {t}{src}, minimum {MIN_TIMEOUT}")

if checked == 0:
    print("  no containers found in the render"); sys.exit(2)
if rc == 0:
    print(f"  all {checked} containers meet the cpu, memory and probe conventions")
sys.exit(rc)
PY
)
printf '%s' "$RENDERED" | python3 -c "$PYSRC"

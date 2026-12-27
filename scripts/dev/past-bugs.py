#!/usr/bin/env python3
"""Rules drawn from bugs this project shipped, each checked over every configuration it depends on, and replayed on the
version that had the bug.

A test written for one bug usually pins the one configuration that showed it, and the next bug is in another one. Each rule
here states what must hold for ANY configuration and enumerates them. RULES names the bug, and the commit that still had it:
`--replay` runs the same rule on that commit and fails unless the rule turns red there, for the expected reason. A rule that
cannot find its own bug proves nothing.

Everything is offline of any cloud: stubbed commands and mocked providers (rung: mocked). It needs tofu, jq, git, bash and
PyYAML, the OpenTofu registry for the provider schemas, and the origin remote for the old commits.

  past-bugs.py                 check this checkout
  past-bugs.py --replay        run each rule on the commit that had its bug
  past-bugs.py --only NAME     one rule (repeatable); --root DIR checks another tree; --list prints the rules
"""
import argparse
import collections
import concurrent.futures
import itertools
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

import yaml

REPO = Path(__file__).resolve().parents[2]
TOFU = "infrastructure/opentofu"
JOBS = max(2, os.cpu_count() or 2)
# The wrapper setup-opentofu installs in CI writes its own lines into stdout; the real binary sits beside it.
WRAPPED = Path(os.environ.get("TOFU_CLI_PATH", "/nonexistent")) / "tofu-bin"
TOFU_BIN = str(WRAPPED) if WRAPPED.exists() else "tofu"
Result = collections.namedtuple("Result", "cases failures")   # how many configurations were judged, what each red one says


class CannotRun(Exception):
    """The rule could not be evaluated: never a pass, and never the red a replay is looking for."""


def sh(cmd, cwd=None, env=None, timeout=300):
    return subprocess.run([str(c) for c in cmd], cwd=cwd, env={**os.environ, **(env or {})}, capture_output=True, text=True,
                          timeout=timeout, stdin=subprocess.DEVNULL)


def parallel(fn, items):
    with concurrent.futures.ThreadPoolExecutor(JOBS) as pool:
        return list(pool.map(fn, items))


def write(path, text, mode=0o644):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text)
    path.chmod(mode)


# --- cluster-upgrade.sh, driven to the end and stopped at every step ---------------------------------------------------
#
# The real script runs against a small world: two nodes, the images the account holds, the env file. `task` is what changes
# the world, and it refuses what a cluster refuses. STOP=<n>:<when> makes the nth task fail, before or after it took effect.
UPGRADE_STUB = r"""#!/usr/bin/env bash
W="$WORLD"; me="$(basename "$0")"; all="$*"
pin() { local v; v="$(sed -nE "s/^$1[[:space:]]*=[[:space:]]*\"([^\"]+)\".*/\1/p" "$TFV")"; echo "${v:-$(cat "$W/default_$1")}"; }
minor() { sed -E 's/^v?1\.([0-9]+).*/\1/' <<<"$1"; }
fits() { jq -e --arg t "1.$(minor "$1")" --argjson k "$(minor "$2")" '.talos_minors[$t] | . != null and .k8s_min <= $k and $k <= .k8s_max' "$SUPPORT" >/dev/null; }
if [ "$me" = kubectl ]; then
  case "$all" in
    *custom-columns*kubeletVersion*) cat "$W/k8s" "$W/k8s" ;;
    *custom-columns*osImage*) sed 's/.*/Talos (&)/' "$W/cp" "$W/worker" ;;
    *jsonpath*kubeletVersion*) cat "$W/k8s" "$W/k8s" ;;
    *jsonpath*osImage*) sed 's/.*/Talos (&)/' "$W/cp" "$W/worker" ;;
  esac
  exit 0
fi
[ "$me" = task ] || exit 0
n=$(( $(cat "$W/n") + 1 )); echo "$n" >"$W/n"; echo "$n $all" >>"$W/calls"
stop() { [ "${STOP:-}" = "$n:$1" ] && { echo "stub: task $n stopped $1 its effect" >&2; exit 1; }; return 0; }
refuse() { echo "REFUSED $*" | tee -a "$W/refused" >&2; exit 1; }
stop before
case "$all" in
  image-build*) v="${all#*VERSION=}"; echo "${v%% *}" >>"$W/images" ;;
  infra-apply*)
    t="$(pin talos_version)"; k="$(pin kubernetes_version)"
    grep -qx "$t" "$W/images" || refuse "the plan pins Talos $t and the account has no such image"
    fits "$t" "$k" || refuse "the plan pins the unsupported pair Talos $t / Kubernetes $k"
    for run in $(cat "$W/cp" "$W/worker"); do fits "$run" "$k" || refuse "Kubernetes $k was sent to a node running Talos $run"; done
    [ $(( $(minor "$k") - $(minor "$(cat "$W/k8s")") )) -le 1 ] || refuse "Kubernetes skips a minor: $(cat "$W/k8s") to $k"
    echo "$k" >"$W/k8s" ;;
  cluster-roll*--cp-only*) pin talos_version >"$W/cp" ;;
  cluster-roll*--workers-only*) pin talos_version >"$W/worker" ;;
esac
stop after
exit 0
"""


def upgrade_world(root, start, pins, base):
    """A fake checkout whose scripts are the real ones of `root`. pins: which of the two versions the env file names."""
    w = Path(tempfile.mkdtemp(dir=base))
    cluster = root / TOFU / "cluster"
    variables = (cluster / "variables.tf").read_text()
    default = {k: re.search(rf'variable "{k}".*?default\s*=\s*"([^"]+)"', variables, re.S).group(1)
               for k in ("talos_version", "kubernetes_version")}
    fake = w / "root" / TOFU / "cluster"
    tfv = fake / "envs" / "management-scaleway.tfvars"
    running = dict(zip(("talos_version", "kubernetes_version"), start))
    write(tfv, 'cluster_name = "t"\n' + "".join(f'{k} = "{running[k]}"\n' for k in pins))
    for f in ("variables.tf", "version-support.json"):
        (fake / f).symlink_to(cluster / f)
    (w / "root/scripts").symlink_to(root / "scripts")
    # The script finds its root from its own path, so it needs a real directory there, not the link above.
    (w / "root/scripts").unlink()
    (w / "root/scripts/dev").mkdir(parents=True)
    (w / "root/scripts/dev/cluster-upgrade.sh").symlink_to(root / "scripts/dev/cluster-upgrade.sh")
    for name in ("kubectl", "task", "talosctl", "flux"):
        write(w / "bin" / name, UPGRADE_STUB, 0o755)
    write(w / "bin/sleep", '#!/bin/sh\nexec "$REAL_SLEEP" 0.05\n', 0o755)
    for name, text in {"cp": start[0], "worker": start[0], "images": start[0], "k8s": start[1], "n": "0", "refused": None,
                       "default_talos_version": default["talos_version"],
                       "default_kubernetes_version": default["kubernetes_version"]}.items():
        write(w / name, "" if text is None else text + "\n")
    return w, tfv, default


def upgrade_run(w, tfv, stop=""):
    write(w / "n", "0\n")
    env = {"WORLD": str(w), "TFV": str(tfv), "SUPPORT": str(w / "root" / TOFU / "cluster/version-support.json"), "STOP": stop,
           "PATH": f"{w / 'bin'}:{os.environ['PATH']}", "REAL_SLEEP": shutil.which("sleep"),
           "UPGRADE_TALOS_TO": "", "UPGRADE_K8S_TO": "", "DRY_RUN": "", "UPGRADE_SKIP_SNAPSHOT": ""}
    with open(w / "out", "w") as out:   # a file: the script leaves probes behind that would hold a pipe open
        rc = subprocess.run(["bash", str(w / "root/scripts/dev/cluster-upgrade.sh"), "scaleway", "management", "/dev/null"],
                            env={**os.environ, **env}, stdout=out, stderr=out, stdin=subprocess.DEVNULL, timeout=120).returncode
    return rc, (w / "out").read_text()


def upgrade_starts(root):
    """Every supported pair from which the shipped pair is up, on a patch no release ships."""
    cluster = root / TOFU / "cluster"
    minors = json.loads((cluster / "version-support.json").read_text())["talos_minors"]
    text = (cluster / "variables.tf").read_text()
    to = [int(re.search(rf'variable "{k}".*?default\s*=\s*"v1\.(\d+)', text, re.S).group(1))
          for k in ("talos_version", "kubernetes_version")]
    return [(f"v{t}.1", f"v1.{k}.1") for t, r in minors.items() for k in range(r["k8s_min"], r["k8s_max"] + 1)
            if int(t.split(".")[1]) <= to[0] and k <= to[1]]


PINS = [("talos_version", "kubernetes_version"), ("talos_version",), ("kubernetes_version",), ()]


def fleet(w):
    return tuple((w / f).read_text().strip() for f in ("cp", "worker", "k8s"))


def rule_upgrade_path(root):
    """From every supported pair and whatever the env file pins, the climb only sends a node what it can run, and lands."""
    def one(case, base):
        start, pins = case
        w, tfv, default = upgrade_world(root, start, pins, base)
        rc, out = upgrade_run(w, tfv)
        want = (default["talos_version"], default["talos_version"], default["kubernetes_version"])
        refused = (w / "refused").read_text().strip()
        if rc == 0 and fleet(w) == want and not refused:
            return None
        why = refused or f"rc {rc}, fleet {fleet(w)}, wanted {want}: {out.strip().splitlines()[-1] if out.strip() else 'no output'}"
        return f"from Talos {start[0]} / Kubernetes {start[1]}, env file pins {list(pins) or 'nothing'}: {why}"
    cases = list(itertools.product(upgrade_starts(root), PINS))
    with tempfile.TemporaryDirectory() as base:
        return Result(len(cases), [f for f in parallel(lambda c: one(c, base), cases) if f])


def rule_upgrade_stop(root):
    """Stopped at any step, before or after that step took effect, an upgrade leaves an env file the cluster can plan with,
    and the same command run again finishes the job."""
    starts = upgrade_starts(root)
    # One patch, one Talos minor, one Kubernetes minor and the longest climb: every kind of step, first and last.
    top = starts[-1]
    lower_k = (top[0], starts[-2][1])
    lower_t = next(s for s in reversed(starts) if s[0] != top[0])
    kinds = [top, lower_k, lower_t]

    def dry(case, base):
        w, tfv, _ = upgrade_world(root, case[0], case[1], base)
        if upgrade_run(w, tfv)[0]:
            return []   # an upgrade that fails on its own is what upgrade-path reports
        return [(case, n, when) for n in range(1, int((w / "n").read_text()) + 1) for when in ("before", "after")]

    def one(item, base):
        (start, pins), n, when = item
        w, tfv, default = upgrade_world(root, start, pins, base)
        original = tfv.read_text()
        rc, _ = upgrade_run(w, tfv, f"{n}:{when}")
        step = (w / "calls").read_text().splitlines()[-1].split(" ", 1)[1]
        where = f"from {start[0]}/{start[1]}, env file pins {list(pins) or 'nothing'}, stopped {when} `task {step}`"
        if rc == 0:
            return f"{where}: the script reports success"
        text = tfv.read_text()
        pin = re.search(r'^talos_version *= *"([^"]+)"', text, re.M)
        talos = pin.group(1) if pin else default["talos_version"]
        if text != original and talos not in (w / "images").read_text().split():
            return f"{where}: the env file is left on Talos {talos}, which has no image: the cluster can no longer plan"
        rc, out = upgrade_run(w, tfv)
        want = (default["talos_version"], default["talos_version"], default["kubernetes_version"])
        if fleet(w) != want or (rc and "would upgrade nothing" not in out):
            return f"{where}: running it again does not finish (rc {rc}, fleet {fleet(w)})"
        return None
    with tempfile.TemporaryDirectory() as base:
        items = sum(parallel(lambda c: dry(c, base), list(itertools.product(kinds, PINS))), [])
        if not items:
            raise CannotRun("no upgrade runs to its end, so there is no step to stop")
        return Result(len(items), [f for f in parallel(lambda i: one(i, base), items) if f])


# --- buckets -----------------------------------------------------------------------------------------------------------
AWS_STUB = r"""#!/usr/bin/env bash
ep=; b=; prev=
for a in "$@"; do
  case "$prev" in --endpoint-url) ep="$a" ;; --bucket) b="$a" ;; esac
  case "$a" in s3://*) b="${a#s3://}"; b="${b%%/*}" ;; esac; prev="$a"
done
case "$*" in
  *head-bucket*|*head-object*) exit 1 ;;
  *"s3 mb "*|*create-bucket*) echo "$b $ep" >>"$CREATED" ;;
esac
exit 0
"""


def published_buckets(root, combos, base):
    """The names OpenTofu publishes to the cluster, from its own expressions (backup.tf), evaluated by tofu."""
    text = (root / TOFU / "cluster/backup.tf").read_text()
    names = ("backup_project", "backup_bucket_prefix", "backup_data_bucket")
    lines = [re.search(rf"^\s*{n}\s*=.*$", text, re.M) for n in names]
    if not all(lines):
        raise CannotRun("backup.tf no longer defines " + ", ".join(names))
    body = "\n".join(m.group(0) for m in lines)
    mod = Path(base) / "names"
    write(mod / "m/main.tf", 'variable "cluster_name" {}\nvariable "bucket_suffix" {}\nvariable "environment" {}\n'
          'variable "backup_provider_short" {}\nlocals {\nbackup_provider_short = var.backup_provider_short\n' + body +
          '\n}\noutput "b" { value = local.backup_data_bucket }\n')
    write(mod / "main.tf", 'variable "c" {}\nmodule "m" {\n  source = "./m"\n  for_each = var.c\n  cluster_name = each.value.name\n'
          "  bucket_suffix = each.value.suffix\n  environment = each.value.env\n  backup_provider_short = each.value.provider\n}\n"
          'output "names" { value = { for k, m in module.m : k => m.b } }\n')
    write(mod / "c.auto.tfvars.json", json.dumps({"c": {str(i): c for i, c in enumerate(combos)}}))
    for cmd in (["init", "-backend=false"], ["apply", "-auto-approve"]):
        r = sh([TOFU_BIN, *cmd, "-input=false", "-no-color"], cwd=mod)
        if r.returncode:
            raise CannotRun(f"tofu {cmd[0]} on the bucket names: {r.stderr[-400:]}")
    out = json.loads(sh([TOFU_BIN, "output", "-json", "names"], cwd=mod).stdout)
    return [out[str(i)] for i in range(len(combos))]


ENDPOINTS = {"scaleway": ("https://s3.fr-par.scw.cloud", "fr-par"), "ovh": ("https://s3.eu-west-par.io.cloud.ovh.net", "eu-west-par"),
             "outscale": ("https://oos.eu-west-2.outscale.com", "eu-west-2")}


def rule_buckets(root):
    """Every application-backup bucket the cluster is told about exists after an install, on the store it is told about."""
    combos = [dict(zip(("name", "suffix", "env", "provider", "replica", "immut"), v)) for v in itertools.product(
        ("example", "example-two"), ("", "a1b2c3"), ("dev", "prod"), ENDPOINTS, ENDPOINTS,
        (None, "off", "versioned", "governance", "compliance"))]
    # A production cluster whose replica sits on its own cloud is refused on purpose.
    combos = [c for c in combos if not (c["env"] == "prod" and c["provider"] == c["replica"])]

    def one(item, base):
        i, (c, name) = item
        d = Path(base) / str(i)
        (ep, rg), (rep, rrg) = ENDPOINTS[c["provider"]], ENDPOINTS[c["replica"]]
        write(d / "t.tfvars", f'cluster_name = "{c["name"]}"\ncluster_role = "management"\nenvironment = "{c["env"]}"\n'
              + (f'bucket_suffix = "{c["suffix"]}"\n' if c["suffix"] else "")
              + (f'backup_immutability = "{c["immut"]}"\n' if c["immut"] else "")
              + f's3_primary_endpoint = "{ep}"\ns3_primary_region = "{rg}"\ns3_replica_endpoint = "{rep}"\ns3_replica_region = "{rrg}"\n'
              f'node_distribution = {{\n  {c["provider"]} = {{ control_planes = 3, workers = 3 }}\n}}\n')
        keys = {f"{p}_AWS_{k}": "STUB" for p in ("SCW", "OVH", "OSC", "OUTSCALE") for k in ("ACCESS_KEY_ID", "SECRET_ACCESS_KEY")}
        write(d / "created", "")
        r = sh(["bash", root / "scripts/internal/ensure-buckets.sh", d / "t.tfvars"],
               env={**keys, "CREATED": str(d / "created"), "PATH": f"{Path(base) / 'bin'}:{os.environ['PATH']}"})
        have = set((d / "created").read_text().splitlines())
        if not have:
            raise CannotRun(f"ensure-buckets.sh created nothing for {c}: {(r.stdout + r.stderr)[-300:]}")
        lost = [b for b in (f"{name} {ep}", f"{name}-backup {rep}") if b not in have]
        return f"{c}: the cluster is told about {', '.join(lost)}, which nothing creates" if lost else None
    with tempfile.TemporaryDirectory() as base:
        write(Path(base) / "bin/aws", AWS_STUB, 0o755)
        names = published_buckets(root, combos, base)
        return Result(len(combos), [f for f in parallel(lambda i: one(i, base), list(enumerate(zip(combos, names)))) if f])


# --- OpenTofu modules, with every provider mocked ----------------------------------------------------------------------
def tofu_copy(root, base):
    """The tree without any .terraform or env file, so a test can neither read nor write a real cluster's files."""
    dst = Path(base) / "opentofu"
    shutil.copytree(root / TOFU, dst, symlinks=True,
                    ignore=shutil.ignore_patterns(".terraform", "*.tfvars", "kubeconfig*", "talosconfig*", "*.tfstate*", "*.tfplan"))
    return dst


def tofu_runs(tree, module, header, runs):
    """Run the generated `runs` ({name: HCL body}) in the module and return the names that failed, with the message."""
    d = tree / module
    lock = tree / "cluster/.terraform.lock.hcl"   # the provider versions of that tree; the first releases committed none
    shutil.copy(lock if lock.exists() else REPO / TOFU / "cluster/.terraform.lock.hcl", d / ".terraform.lock.hcl")
    shutil.rmtree(d / "tests", ignore_errors=True)
    write(d / "tests/gen.tftest.hcl", header + "".join(f'run "{n}" {{\n{b}\n}}\n' for n, b in runs.items()))
    cache = Path(tempfile.gettempdir()) / "oa-past-bugs-plugins" / module.replace("/", "-")
    cache.mkdir(parents=True, exist_ok=True)
    env = {"TF_PLUGIN_CACHE_DIR": str(cache), "TF_PLUGIN_CACHE_MAY_BREAK_DEPENDENCY_LOCK_FILE": "1"}
    r = sh([TOFU_BIN, "init", "-backend=false", "-input=false", "-no-color"], cwd=d, env=env)
    if r.returncode:
        raise CannotRun(f"tofu init in {module}: {r.stderr[-600:]}")
    r = sh([TOFU_BIN, "test", "-no-color", "-json"], cwd=d, env=env, timeout=600)
    status, errors = {}, collections.defaultdict(list)
    for line in r.stdout.splitlines():
        e = json.loads(line)
        if e.get("type") == "test_run" and e["test_run"].get("status"):
            status[e["test_run"]["run"]] = e["test_run"]["status"]
        elif e.get("type") == "diagnostic" and e["diagnostic"]["severity"] == "error":
            errors[e.get("@testrun", "")].append(e["diagnostic"]["summary"] + ": " + e["diagnostic"].get("detail", ""))
    other = {n: m for n, m in errors.items() if not all(x.startswith("Test assertion failed") for x in m)}
    if set(status) != set(runs) or other:
        raise CannotRun(f"{module}: {len(status)} of {len(runs)} runs reported; {str(other or r.stderr)[:800]}")
    return [errors[n][0].split(": ", 1)[1] for n in runs if status[n] != "pass"]


SPREAD = {   # module: (mocked provider, VM resource, zone attribute, zone input, zones, other inputs)
    "scw": ("scaleway", "scaleway_instance_server", "zone", "additional_zones", ["fr-par-1", "fr-par-2", "fr-par-3"],
            'image_id = "fr-par-1/11111111-1111-1111-1111-111111111111"\n deploy_app_lb = false'),
    "ovh": ("openstack", "openstack_compute_instance_v2", "availability_zone", "availability_zones", ["a", "b", "c"],
            'image_id = "talos"'),
    "outscale": ("outscale", "outscale_vm", None, "availability_zones", ["eu-west-2a", "eu-west-2b", "eu-west-2c"],
                 'image_id = "ami-11111111"'),
    "proxmox": ("proxmox", "proxmox_virtual_environment_vm", "node_name", "node_names", ["pve1", "pve2", "pve3"],
                'gateway_ip = "10.0.0.1"\n apiserver_vip = "10.0.0.100"\n talos_image_file_id = "local:iso/talos.img"'),
}


def rule_spread(root):
    """Control planes and workers use as many failure domains as they can, on every provider, whatever the counts."""
    def one(item):
        module, (provider, vm, attr, zone_var, zones, extra) = item
        runs = {}
        for cp, wk, z in itertools.product((1, 3, 5), (1, 2, 3, 4), (1, 2, 3)):
            asserts = ""
            for role, n in (("control_plane", cp), ("worker", wk)):
                # Outscale places a VM by its subnet. A mocked subnet has no real id, so what is read is the subnet's own zone.
                # The [*] works on one subnet as on a list of them.
                places = f"{vm}.{role}[*].{attr}" if attr else "outscale_subnet.private[*].subregion_name"
                asserts += (f'  assert {{\n    condition = length(distinct({places})) >= {min(n, z)}\n    error_message = '
                            f'"{module}: {n} {role} node(s), {z} zone(s) given, fewer than {min(n, z)} used"\n  }}\n')
            target = f"{vm}.control_plane, {vm}.worker"
            runs[f"cp{cp}_w{wk}_z{z}"] = (f"  command = plan\n  plan_options {{ target = [{target}] }}\n  variables {{\n"
                                          f"    control_plane_count = {cp}\n    worker_count = {wk}\n"
                                          f"    {zone_var} = {json.dumps(zones[:z])}\n  }}\n{asserts}")
        # Security rules are written from these addresses, and the scaleway provider checks they are addresses.
        ips = "".join(f'  mock_resource "{t}" {{\n    defaults = {{ {a} = "192.0.2.10" }}\n  }}\n' for t, a in
                      (("scaleway_instance_ip", "address"), ("scaleway_lb_ip", "ip_address")) if module == "scw")
        header = (f'mock_provider "{provider}" {{\n{ips}}}\nvariables {{\n cluster_name = "t"\n admin_ip = ["192.0.2.1/32"]\n {extra}\n}}\n')
        return len(runs), tofu_runs(tree, f"modules/providers/{module}", header, runs)
    with tempfile.TemporaryDirectory() as base:
        tree = tofu_copy(root, base)
        res = parallel(one, SPREAD.items())
        return Result(sum(n for n, _ in res), sum((f for _, f in res), []))


def rule_grow(root):
    """Adding or removing the last worker changes nothing in the config of the nodes that stay, nor re-applies it."""
    features = {
        "defaults": "",
        "zones": "",
        "zones_and_options": 'node_baseline = { sysctls = true, kubelet_server_tls = true }\n node_monitor_grace_period_seconds = 30\n'
                             ' node_nameservers = [{ address = "192.0.2.53", protocol = "Do53" }]\n talos_api_access_namespaces = ["foundation-databases"]',
    }
    runs = {}
    for f, cp in itertools.product(features, (1, 3)):
        for w in range(1, 7):
            z = lambda n: json.dumps([f"z-{i % 3}" for i in range(n)])  # noqa: E731
            zones = f"node_zones = {{ control_plane = {z(cp)}, worker = {z(w)} }}\n" if f != "defaults" else ""
            name, prev = f"{f}_cp{cp}_w{w}", f"{f}_cp{cp}_w{w - 1}"
            asserts = before = ""
            if w > 1:
                before = f"gen_prev = {{ workers = run.{prev}.gen_workers, cp = run.{prev}.gen_cp, version = run.{prev}.gen_version }}"
                what = f"{f}, {cp} control plane(s), worker {w - 1} to {w}"
                asserts = (f'  assert {{\n    condition = slice(output.gen_workers, 0, {w - 1}) == var.gen_prev.workers\n'
                           f'    error_message = "{what}: the config of a worker that stays changes"\n  }}\n')
                # A CoreDNS replica per node up to three, one zone each: until then the control planes' manifest has to change.
                if cp + w - 1 >= 3 and (f == "defaults" or cp == 3 or w > 3):
                    asserts += (f'  assert {{\n    condition = output.gen_cp == var.gen_prev.cp && output.gen_version == var.gen_prev.version\n'
                                f'    error_message = "{what}: every node gets its config re-applied"\n  }}\n')
            ips = lambda b, n: json.dumps([f"10.0.0.{b + i}" for i in range(n)])  # noqa: E731
            runs[name] = (f"  command = apply\n  variables {{\n control_plane_count = {cp}\n worker_count = {w}\n"
                          f" control_plane_ips = {ips(10, cp)}\n worker_ips = {ips(20, w)}\n {zones} {features[f]}\n {before}\n  }}\n{asserts}")
    header = '''mock_provider "talos" {}
mock_provider "random" {}
variables {
  cluster_name = "t"
  cluster_endpoint = "https://10.0.0.9:6443"
  k8s_lb_ip = "10.0.0.9"
  talos_version = "v1.14.2"
  kubernetes_version = "v1.37.1"
  config_delivery = "apply"
  skip_port_ready_wait = true
  skip_health_check = true
  secrets_prevent_destroy = false
  cilium_manifest = "apiVersion: v1\\nkind: ConfigMap\\n"
}
override_data {
  target = data.talos_machine_configuration.control_plane
  values = { machine_configuration = "version: v1alpha1\\n" }
}
'''
    with tempfile.TemporaryDirectory() as base:
        tree = tofu_copy(root, base)
        write(tree / "modules/talos/gen_outputs.tf", '''
variable "gen_prev" {
  type    = any
  default = null
}
output "gen_workers" { value = [for c in data.talos_machine_configuration.worker : nonsensitive(sha256(jsonencode(c.config_patches)))] }
output "gen_cp" { value = [for c in data.talos_machine_configuration.control_plane : nonsensitive(sha256(jsonencode(c.config_patches)))] }
output "gen_version" { value = terraform_data.machine_config_version[0].input }
''')
        return Result(len(runs), tofu_runs(tree, "modules/talos", header, runs))


# --- a plan that would add or lose a node through infra-apply ----------------------------------------------------------
def rule_infra_apply(root):
    """`infra-apply` never applies a plan that creates or deletes a node of a bootstrapped cluster, whatever the provider."""
    task = yaml.safe_load((root / "Taskfile.yml").read_text())["tasks"]["infra-apply"]
    text = "\n".join(c for c in task["cmds"] if isinstance(c, str))
    guards = sorted(set(re.findall(r"refuse-node-deletes\.sh((?: --[a-z-]+)*) ", text)))
    applies = len(re.findall(r"^\s*tofu apply ", text, re.M))
    if not guards or not applies:
        raise CannotRun("infra-apply no longer calls refuse-node-deletes.sh before `tofu apply`")
    # Every resource that is one per node, read from the provider modules themselves.
    nodes = []
    for tf in sorted((root / TOFU / "modules/providers").glob("*/*.tf")):
        for rtype, name, body in re.findall(r'^resource "(\w+)" "(\w+)" \{\n(.*?)^\}', tf.read_text(), re.M | re.S):
            if re.search(r"^\s*count\s*=\s*var\.(control_plane|worker)_count\s*$", body, re.M):
                nodes.append((tf.parent.name, f"{rtype}.{name}", name, rtype))
    if len({n[0] for n in nodes}) < 4:
        raise CannotRun(f"per-node resources found in {sorted({n[0] for n in nodes})} only")
    cases = [(g, n, a) for g in guards for n in nodes for a in ("create", "delete")]

    def one(item, base):
        i, (guard, (module, address, name, rtype), action) = item
        d = Path(base) / str(i)
        plan = {"resource_changes": [{"address": f"module.{module}[0].{address}[3]", "mode": "managed", "type": rtype, "name": name,
                                      "change": {"actions": [action]}}]}
        write(d / "plan", json.dumps(plan))
        shutil.copy(root / "scripts/internal/refuse-node-deletes.sh", d)
        write(d / "bootstrap-in-state.sh", "#!/bin/sh\necho true\n", 0o755)
        write(d / "bin/tofu", f'#!/bin/sh\ncat "{d}/plan"\n', 0o755)
        r = sh(["bash", d / "refuse-node-deletes.sh", *guard.split(), d / "plan"], env={"PATH": f"{d / 'bin'}:{os.environ['PATH']}"})
        return None if r.returncode == 1 and address in r.stderr else f"infra-apply would {action} {module} {address} (guard{guard or ' with no option'})"
    with tempfile.TemporaryDirectory() as base:
        return Result(len(cases), [f for f in parallel(lambda i: one(i, base), list(enumerate(cases))) if f])


# --- Cilium: an apply removes no key ------------------------------------------------------------------------------------
def git_show(ref, path):
    r = sh(["git", "-C", REPO, "show", f"{ref}:{path}"])
    if r.returncode:
        raise CannotRun(f"git show {ref}:{path}: {r.stderr.strip()}")
    return r.stdout


def cilium_config(text):
    for doc in text.split("\n---\n"):
        if re.search(r"^kind: ConfigMap$", doc, re.M) and re.search(r"^  name: cilium-config$", doc, re.M):
            return set(yaml.safe_load(doc)["data"])
    raise CannotRun("no cilium-config ConfigMap in the manifest")


def rule_cilium_keys(root):
    """A cilium-config key a running cluster has and the new manifest drops is named in docs/upgrade.md: applying a manifest
    leaves the key in place, and the agent keeps obeying it."""
    released = re.findall(r"^## \[(\d+\.\d+\.\d+)\]", (root / "CHANGELOG.md").read_text(), re.M)
    known = {line.rsplit("/", 1)[1] for line in sh(["git", "-C", REPO, "ls-remote", "--tags", "--refs", "origin"]).stdout.splitlines()}
    if not known:
        raise CannotRun("the tags of origin cannot be read")
    # The two latest releases: the one a cluster leaves, and the one before it while the changelog of the next is being written.
    bases = [t for t in released if t in known][:2]
    upgrade = (root / "docs/upgrade.md").read_text()
    failures, cases = [], 0
    for tag, name in itertools.product(bases, ("cilium.yaml", "cilium-hubble-drops.yaml")):
        path = f"{TOFU}/cluster/bootstrap-manifests/{name}"
        fetch(f"refs/tags/{tag}")
        cases += 1
        gone = cilium_config(git_show(f"refs/tags/{tag}", path)) - cilium_config((root / path).read_text())
        failures += [f"{name}: `{k}` of {tag} is gone from the new manifest and docs/upgrade.md does not name it"
                     for k in sorted(gone) if f"`{k}" not in upgrade]
    return Result(cases, failures)


# --- the table ----------------------------------------------------------------------------------------------------------
Rule = collections.namedtuple("Rule", "check bug had_it says overlay", defaults=({},))
RULES = {
    "upgrade-path": Rule(rule_upgrade_path, "#279: a climb sent the final Kubernetes to nodes still on the old Talos",
                         "d7cd43b8b8647daac62f5075acf97bdc8a29a111", r"env file pins nothing: REFUSED Kubernetes v1\.\d+\.\d+ was sent to a node running Talos"),
    "upgrade-stop": Rule(rule_upgrade_stop, "lab 0.5.2 on OVH: a failed image build left talos_version on a version with no image",
                         "refs/tags/0.6.1", r"stopped before `task image-build .*which has no image"),
    "backup-buckets": Rule(rule_buckets, "#391: a default install never created the replica bucket its backups are copied to",
                           "refs/tags/0.3.2", r"-backup https://\S+, which nothing creates"),
    "node-spread": Rule(rule_spread, "#58: three control planes in one Outscale subregion", "refs/tags/0.1.0",
                        r"outscale: 3 control_plane node\(s\), 3 zone\(s\) given"),
    "worker-grow": Rule(rule_grow, "#420: adding a worker re-applied the config of every worker", "refs/tags/0.5.0",
                        r"the config of a worker that stays changes"),
    "infra-apply-nodes": Rule(rule_infra_apply, "#490: infra-apply created a node it could not reach, and later plans hung",
                              "refs/tags/0.5.1", r"infra-apply would create scw scaleway_instance_server\.worker"),
    # The key was found by a lab before 0.6.1 shipped, so no commit has the bug: 0.6.1 with the upgrade page of 0.6.0 is it.
    "cilium-config": Rule(rule_cilium_keys, "#531: `envoy-xds-mode` stayed behind and cut all L7 traffic", "refs/tags/0.6.1",
                          r"`envoy-xds-mode` of 0\.6\.0 is gone", {"docs/upgrade.md": "refs/tags/0.6.0"}),
}


def fetch(ref):
    """Make a commit or a tag of origin readable: CI checks out one commit only."""
    if sh(["git", "-C", REPO, "cat-file", "-e", f"{ref}^{{commit}}"]).returncode == 0:
        return
    spec = f"+{ref}:{ref}" if ref.startswith("refs/tags/") else ref
    r = sh(["git", "-C", REPO, "fetch", "--quiet", "--depth=1", "--no-tags", "origin", spec])
    if r.returncode:
        raise CannotRun(f"cannot fetch {ref} from origin: {r.stderr.strip()}")


def tree_at(ref, overlay, base):
    fetch(ref)
    dst = Path(base) / "tree"
    dst.mkdir()
    archive = subprocess.Popen(["git", "-C", str(REPO), "archive", ref], stdout=subprocess.PIPE)
    if subprocess.run(["tar", "-x", "-C", str(dst)], stdin=archive.stdout).returncode or archive.wait():
        raise CannotRun(f"git archive {ref} failed")
    for path, other in overlay.items():
        fetch(other)
        (dst / path).write_text(git_show(other, path))
    return dst


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--replay", action="store_true")
    ap.add_argument("--root", type=Path, default=REPO)
    ap.add_argument("--only", action="append", choices=list(RULES))
    ap.add_argument("--list", action="store_true")
    a = ap.parse_args()
    red = 0
    for name, rule in RULES.items():
        if a.only and name not in a.only:
            continue
        if a.list:
            print(f"{name}: {' '.join(rule.check.__doc__.split())}\n    from {rule.bug} ({rule.had_it})")
            continue
        try:
            if a.replay:
                with tempfile.TemporaryDirectory() as base:
                    res = rule.check(tree_at(rule.had_it, rule.overlay, base))
                found = [f for f in res.failures if re.search(rule.says, f)]
                ok = bool(found)
                line = (f"finds its bug at {rule.had_it}: {len(res.failures)} of {res.cases} red, e.g. {found[0]}" if ok else
                        f"does NOT find its bug at {rule.had_it} ({rule.bug}); it says: {res.failures[:2] or 'all green'}")
            else:
                res = rule.check(a.root.resolve())
                ok = not res.failures and res.cases > 0
                line = f"{res.cases} configurations" + ("" if ok else f", {len(res.failures)} red ({rule.bug})" +
                                                        "".join(f"\n      {f}" for f in res.failures[:8]))
        except CannotRun as e:
            ok, line = False, f"could not be evaluated: {e}"
        red += not ok
        print(f"  {'✓' if ok else '✗'} {name}: {line}", flush=True)
    if not a.list:
        print(f"\n{'replay' if a.replay else 'check'}: {red} rule(s) red")
    return 1 if red else 0


if __name__ == "__main__":
    sys.exit(main())

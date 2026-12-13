# Excerpt from the migration playbook test suite (tests/test_playbook.py in the private repository).
# Shown: the fake cloud CLIs, the Google end-to-end test, the AWS setup, health-check and cleanup
# tests, and the Azure cleanup-order test.
# The project fixtures (_project, _outputs) live elsewhere in the suite, so this file does not run alone.
"""Migration playbooks (ADR 0121): the whole move after one sign-in, against fake cloud tools.

Author: Sai Kolanupaka
"""
import json
import os
import subprocess
import sys

import pytest

from iactranslate.cli import main
from iactranslate.playbook import build_playbook
from test_handoff import _outputs, _project

SECRET = "SECRETX-never-on-a-command-line"


# A healthy source over SSH (Windows when PowerShell is asked for); HEALTH_BAD makes it short of disk
# and memory, unhealthy, and cut off from MGN.
SSH_FAKE = r'''echo "ssh $*" >> "$LOG/argv"; cat > /dev/null
if [[ "$*" == *powershell* ]]; then
  if [ -n "${HEALTH_BAD:-}" ]; then
    printf 'state reboot-pending\r\nrootkb 500000\r\nmemkb 200000\r\nnet no\r\nfailed Spooler\r\nrunning W3SVC\r\n'
  else
    printf 'state running\r\nrootkb 40000000\r\nmemkb 4000000\r\nnet ok\r\nrunning W3SVC\r\nrunning sshd\r\n'
  fi
elif [ -n "${HEALTH_BAD:-}" ]; then
  printf 'state degraded\nrootkb 900000\ntmpkb 2000000\ntmpexec yes\nmemkb 4000000\nnet no\n'
  printf 'failed cron.service\nrunning sshd.service\n'
else
  printf 'state running\nrootkb 9000000\ntmpkb 2000000\ntmpexec yes\nmemkb 4000000\nnet ok\n'
  printf 'running sshd.service\nrunning nginx.service\n'
fi'''

FAKES = {
    "ssh": SSH_FAKE,
    "tofu": r'''echo "tofu $*" >> "$LOG/argv"
case "$1" in output) cat "$OUTPUTS" ;; show) echo "Plan: 13 to add" ;; esac''',
    "iactranslate": r'''echo "iactranslate $*" >> "$LOG/argv"
exec "$PY" -c 'import sys; from iactranslate.cli import main; sys.exit(main(sys.argv[1:]))' "$@"''',
    "gcloud": r'''echo "gcloud $*" >> "$LOG/argv"
case "$*" in
  "auth print-access-token") echo tok ;;
  *"projects describe"*) echo 123 ;;
  *"services list"*) echo compute.googleapis.com ;;
  *"machine-types describe"*) echo 2 ;;
  *"regions describe"*) [ -n "${HEALTH_BAD:-}" ] && u=23 || u=2
    echo '{"quotas":[{"metric":"CPUS","limit":24.0,"usage":'$u'.0}]}' ;;
esac''',
    "aws": r'''echo "aws $*" >> "$LOG/argv"
case "$*" in
  *"sts get-caller-identity"*Account*) echo 111122223333 ;;
  *"sts get-caller-identity"*) echo arn:aws:iam::111122223333:user/me ;;
  *describe-instances*) s="$*"; n="${s#*Values=}"; echo "i-${n%% *}" ;;
  *describe-instance-status*) s="$*"; for i in ${s#*--instance-ids }; do case "$i" in --*) break ;; esac
      [ -n "${HEALTH_BAD:-}" ] && echo "$i running impaired ok" || echo "$i running ok ok"; done ;;
  *"iam get-user"*) exit 1 ;;
  *list-access-keys*) echo 0 ;;
  *create-access-key*) echo '{"AccessKey":{"AccessKeyId":"AKIATEST","SecretAccessKey":"'"$SECRET"'"}}' ;;
esac''',
    "curl": r'''echo "curl $*" >> "$LOG/argv"
m=GET; u=""; body=no
while [ $# -gt 0 ]; do
  case "$1" in -X) m=$2; shift ;; --data-binary) body=yes; shift ;; http*) u=$1 ;; esac; shift
done
[ "$body" = yes ] && { cat >> "$LOG/bodies"; echo >> "$LOG/bodies"; } || cat > /dev/null
case "$m $u" in
  "POST "*"/sources?sourceId="*) touch "$LOG/source"; echo '{"name":"op"}' ;;
  "GET "*":fetchInventory"*) python3 -c 'import json,sys; print(json.dumps({"awsVms": {"details": [
      {"vmId": "i-" + n, "displayName": n} for n in sys.argv[1:]]}}))' $NAMES ;;
  "POST "*"migratingVms?migratingVmId="*) touch "$LOG/mvm-${u##*=}"; echo '{}' ;;
  "GET "*"/migratingVms/"*) s="${u##*/}"
    [ -f "$LOG/mvm-$s" ] && echo '{"state":"ACTIVE","lastSync":{"lastSyncTime":"t"}}' || echo '{}' ;;
  "GET "*"/sources/"*)
    [ -f "$LOG/source" ] && echo '{"aws":{"state":"ACTIVE"}}' || echo '{"error":{"status":"NOT_FOUND"}}' ;;
  *) echo '{}' ;;
esac''',
}


def _fake_env(tmp_path, project, names):
    bin_dir, log = tmp_path / "bin", tmp_path / "log"
    bin_dir.mkdir()
    log.mkdir()
    for name, body in FAKES.items():
        f = bin_dir / name
        f.write_text("#!/usr/bin/env bash\n" + body + "\n")
        f.chmod(0o755)
    env = dict(os.environ, PATH=f"{bin_dir}:{os.environ['PATH']}", LOG=str(log), PY=sys.executable,
               OUTPUTS=str(_outputs(tmp_path, project)), SECRET=SECRET, NAMES=" ".join(names), IAM_WAIT="0")
    return env, log


def test_google_playbook_runs_from_network_to_replication_with_one_sign_in(tmp_path):
    project = _project(tmp_path, "gcp")
    (project / "terraform.tfvars").write_text('gcp_project = "p"\n')
    assert main(["handoff", str(project)]) == 0
    graph = json.loads((project / "graph.json").read_text())
    names = [n["name"] for n in graph["nodes"] if n["kind"] == "instance"]
    env, log = _fake_env(tmp_path, project, names)
    book = project / "handoff" / "playbook.sh"
    run = subprocess.run([str(book), "--yes", "--aws-region", "us-east-2",
                          "preflight", "network", "prepare", "source", "replicate"],
                         env=env, capture_output=True, text=True, stdin=subprocess.DEVNULL)
    assert run.returncode == 0, run.stdout + run.stderr

    argv = (log / "argv").read_text()
    bodies = (log / "bodies").read_text()
    # The key goes from AWS's answer to Google's API through a pipe, never on a command line.
    assert SECRET not in argv
    assert SECRET in bodies
    assert "iactranslate handoff . --outputs outputs.json" in argv
    assert "services enable vmmigration.googleapis.com" in argv
    for n in names:
        assert f"create-tags --resources i-{n} --tags Key=m2vm-migrate,Value=acme" in argv
    posted = [json.loads(b) for b in bodies.splitlines() if b.startswith("{") and "sourceVmId" in b]
    assert sorted(b["sourceVmId"] for b in posted) == sorted(f"i-{n}" for n in names)
    assert all(b["computeEngineTargetDefaults"]["vmName"] for b in posted)
    assert argv.count(":startMigration") == len(names)

    # Finished phases are skipped next time, and settings are remembered.
    state = (project / "handoff" / ".playbook-done").read_text()
    assert "opt:aws-region=us-east-2" in state
    listed = subprocess.run([str(book), "--list"], env=env, capture_output=True, text=True).stdout
    assert "done  replicate" in listed and "done  cutover" not in listed
    again = subprocess.run([str(book), "--yes", "preflight", "source"], env=env, capture_output=True, text=True)
    assert again.returncode == 0 and "skipped" in again.stdout




AWS_FAKE = r'''echo "aws $*" >> "$LOG/argv"
s="$*"
case "$s" in
  *"configure export-credentials"*) echo "export AWS_ACCESS_KEY_ID=AKIAFAKE" ;;
  *"sts get-caller-identity"*Account*) echo 111122223333 ;;
  *"sts get-caller-identity"*) echo arn:aws:iam::111122223333:user/me ;;
  *"freetier"*) echo PAID ;;
  *"describe-instance-type-offerings"*)
    [ -n "${HEALTH_BAD:-}" ] || { v="${s#*Values=}"; echo "${v%% *}" | tr , ' '; } ;;
  *"describe-instance-types"*) "$PY" -c 'import sys; a=sys.argv[1:]
t=a[a.index("--instance-types")+1:a.index("--query")]
print("\n".join(x + "\t2" for x in t))' "$@" ;;
  *"get-service-quota"*) [ -n "${HEALTH_BAD:-}" ] && echo 4.0 || echo 32.0 ;;
  *"describe-instances"*CpuOptions*) echo "1	2" ;;
  *"mgn initialize-service"*) ;;
  *"mgn list-waves --filters"*) "$PY" -c 'import csv,json; print(json.dumps({"items": [{"waveID": "wave-1",
      "name": next(csv.DictReader(open("handoff/mgn-import.csv")))["mgn:wave:name"]}]}))' ;;
  *"mgn list-applications"*) "$PY" -c 'import csv,json; print(json.dumps({"items": [{"applicationID": "app-1",
      "name": next(csv.DictReader(open("handoff/mgn-import.csv")))["mgn:app:name"]}]}))' ;;
  *"mgn list-waves"*|*"describe-replication-configuration-templates"*)
    [ -f "$LOG/template" ] || { echo "UninitializedAccountException" >&2; exit 254; }
    "$PY" -c 'import json,sys; print(json.dumps({"items": [{"replicationConfigurationTemplateID": "rct-1",
      "stagingAreaSubnetId": sorted(json.load(open(sys.argv[1]))["subnet_ids"]["value"].values())[0]}]}))' "$OUTPUTS" ;;
  *"create-replication-configuration-template"*) touch "$LOG/template" ;;
  *"iam create-role"*) n="${s#*--role-name }"; touch "$LOG/role-${n%% *}" ;;
  *"iam get-role"*) n="${s#*--role-name }"; [ -f "$LOG/role-${n%% *}" ] || exit 254 ;;
  *"list-attached-role-policies"*) echo arn:aws:iam::aws:policy/X ;;
  *"list-instance-profiles-for-role"*) ;;
  *"s3api create-bucket"*) touch "$LOG/bucket" ;;
  *"head-bucket"*) [ -f "$LOG/bucket" ] || exit 254 ;;
  *"iam get-instance-profile"*"length("*) echo 0 ;;
  *"iam get-instance-profile"*) exit 254 ;;
  *"start-import"*"--query importTask.importID"*) echo import-1 ;;
  *"start-import"*) echo None ;;
  *"list-imports"*import-1*) echo SUCCEEDED ;;
  *"list-imports"*) echo None ;;
  *"describe-source-servers"*) "$PY" -c 'import json,sys; print(json.dumps({"items": [
      {"sourceServerID": "s-" + n, "userProvidedID": n} for n in sys.argv[1:]]}))' $NAMES ;;
  *"describe-launch-templates"*) echo lt-1 ;;
  *"describe-instances"*"Name=vpc-id"*) echo i-repl ;;
  *"describe-instances"*BlockDeviceMappings*) echo "vol-boot vol-stage" ;;
  *"describe-instances"*) ;;
  *"describe-snapshots"*vol-stage*) echo snap-1 ;;
  *"describe-snapshots"*"Base Snapshot"*) echo snap-base ;;
  *"describe-volumes"*"Base Volume"*) echo vol-base ;;
  *"describe-security-groups"*) echo sg-mgn ;;
esac'''
TOFU_FAKE = r'''echo "tofu $* key=${AWS_ACCESS_KEY_ID:-none}" >> "$LOG/argv"
case "$1" in output) cat "$OUTPUTS" ;; show) echo "Plan: 13 to add" ;; esac'''


def test_aws_playbook_sets_up_mgn_and_imports_with_one_sign_in(tmp_path):
    project = _project(tmp_path, "aws")
    assert main(["handoff", str(project)]) == 0
    graph = json.loads((project / "graph.json").read_text())
    names = [n["name"] for n in graph["nodes"] if n["kind"] == "instance"]
    env, log = _fake_env(tmp_path, project, names)
    for name, body in (("aws", AWS_FAKE), ("tofu", TOFU_FAKE)):
        (tmp_path / "bin" / name).write_text("#!/usr/bin/env bash\n" + body + "\n")
    hosts = tmp_path / "hosts"
    hosts.write_text("".join(f"{n} 192.0.2.1 ubuntu\n" for n in names))
    run = subprocess.run([str(project / "handoff" / "playbook.sh"), "--yes", "--hosts", str(hosts),
                          "preflight", "network", "mgn-setup", "import"],
                         env=env, capture_output=True, text=True, stdin=subprocess.DEVNULL, timeout=120)
    assert run.returncode == 0, run.stdout + run.stderr
    argv = (log / "argv").read_text()
    # OpenTofu gets keys from the CLI sign-in in its environment, whatever kind of sign-in it is.
    assert all("key=AKIAFAKE" in line for line in argv.splitlines() if line.startswith("tofu "))
    # MGN's service roles are made when it isn't initialized (KI-121), and the template comes before
    # waiting for MGN to answer.
    for role in ("ReplicationServerRole", "ConversionServerRole", "LaunchInstanceWithSsmRole",
                 "LaunchInstanceWithDrsRole", "MGHRole", "AgentRole"):
        assert f"create-role --path /service-role/ --role-name AWSApplicationMigration{role}" in argv
    assert "create-replication-configuration-template" in argv
    # The import is followed by its own ID.
    assert "list-imports --filters {\"importIDs\":[\"import-1\"]}" in argv
    # Health checks ran first, and what runs on each source is kept to compare after cutover.
    assert "ok    vCPU quota" in run.stdout
    windows = {n["name"] for n in graph["nodes"] if n["kind"] == "instance"
               and n["attributes"]["image_key"].startswith("windows")}
    assert windows and len(windows) < len(names)
    for n in names:
        saved = (project / "handoff" / "preflight" / f"{n}.services").read_text()
        assert ("W3SVC" if n in windows else "nginx.service") in saved and "\r" not in saved
    assert "powershell" in (log / "argv").read_text()


def test_aws_cleanup_trial_removes_what_mgn_made_before_the_network(tmp_path):
    # KI-141: a trial stopped before finalize left MGN's servers, disks and group in the network.
    project = _project(tmp_path, "aws")
    assert main(["handoff", str(project)]) == 0
    graph = json.loads((project / "graph.json").read_text())
    names = [n["name"] for n in graph["nodes"] if n["kind"] == "instance"]
    env, log = _fake_env(tmp_path, project, names)
    for name, body in (("aws", AWS_FAKE), ("tofu", TOFU_FAKE)):
        (tmp_path / "bin" / name).write_text("#!/usr/bin/env bash\n" + body + "\n")
    book = str(project / "handoff" / "playbook.sh")
    for phases in (["--source", "manual", "preflight", "network", "mgn-setup", "import"], ["cleanup-trial"]):
        run = subprocess.run([book, "--yes", *phases], env=env, capture_output=True, text=True,
                             stdin=subprocess.DEVNULL, timeout=120)
        assert run.returncode == 0, run.stdout + run.stderr
    argv = (log / "argv").read_text()
    for n in names:
        assert f"delete-source-server --source-server-id s-{n}" in argv
    for call in ("delete-application --application-id app-1", "delete-wave --wave-id wave-1",
                 "delete-replication-configuration-template --replication-configuration-template-id rct-1",
                 "delete-launch-template --launch-template-id lt-1", "terminate-instances --instance-ids i-repl",
                 "delete-snapshot --snapshot-id snap-1", "delete-volume --volume-id vol-stage",
                 "delete-security-group --group-id sg-mgn", "s3 rb s3://",
                 "delete-snapshot --snapshot-id snap-base", "delete-volume --volume-id vol-base"):
        assert call in argv, call
    # MGN's service roles go only because this playbook made them.
    assert argv.count("iam delete-role --role-name AWSApplicationMigration") == 6
    assert argv.index("delete-security-group") < argv.index("tofu destroy")


def _unhealthy(tmp_path, target, fakes, args):
    project = _project(tmp_path, target)
    if target == "gcp":
        (project / "terraform.tfvars").write_text('gcp_project = "p"\n')
    assert main(["handoff", str(project)]) == 0
    graph = json.loads((project / "graph.json").read_text())
    names = [n["name"] for n in graph["nodes"] if n["kind"] == "instance"]
    env, log = _fake_env(tmp_path, project, names)
    for name, body in fakes.items():
        (tmp_path / "bin" / name).write_text("#!/usr/bin/env bash\n" + body + "\n")
        (tmp_path / "bin" / name).chmod(0o755)
    hosts = tmp_path / "hosts"
    hosts.write_text("".join(f"{n} 192.0.2.1 ubuntu\n" for n in names))
    env["HEALTH_BAD"] = "1"
    run = subprocess.run([str(project / "handoff" / "playbook.sh"), "--yes", "--hosts", str(hosts), *args,
                          "preflight", "network"], env=env, capture_output=True, text=True,
                         stdin=subprocess.DEVNULL, timeout=120)
    assert run.returncode != 0 and "health check" in run.stderr, run.stdout + run.stderr
    assert "tofu apply" not in (log / "argv").read_text()
    assert "done  preflight" not in subprocess.run([str(project / "handoff" / "playbook.sh"), "--list"],
                                                   env=env, capture_output=True, text=True).stdout
    return run.stdout


def test_aws_preflight_lists_every_failed_health_check_before_changing_anything(tmp_path):
    out = _unhealthy(tmp_path, "aws", {"aws": AWS_FAKE, "tofu": TOFU_FAKE}, [])
    for failed in ("isn't offered in", "vCPU quota", "free on /", "can't reach mgn."):
        assert any(line.strip().startswith("FAIL") and failed in line for line in out.splitlines()), failed
    assert "warn" in out and "degraded" in out
    # Failed or stopped services, a pending Windows restart, disk, memory and the route to MGN all
    # stop the run.
    for failed in ("cron.service", "restart pending", "Spooler", "GB free on the Program Files (x86) drive",
                   "MB of free memory"):
        assert any(line.strip().startswith("FAIL") and failed in line for line in out.splitlines()), failed


def _region(project):
    return next(line.split("=", 1)[1] for line in (project / "handoff" / "playbook.sh").read_text().splitlines()
                if line.startswith("REGION="))


AZ_CLEANUP_FAKE = r'''echo "az $*" >> "$LOG/argv"
s="$*"
case "$s" in
  *"account show --query id"*) echo sub-1 ;;
  "vm show --ids "*"--query"*) echo "/x/networkInterfaces/nic-1"; echo "/x/disks/osdisk-1" ;;
  "vm show --ids "*) [ -f "$LOG/vm-gone" ] && exit 3 || true ;;
  "vm delete"*) touch "$LOG/vm-gone" ;;
  "group show"*) true ;;
  "rest --method get"*"/replicationFabrics?"*)
    if [ -f "$LOG/fabric-gone" ]; then echo '{"value":[]}'; else echo '{"value":[{"name":"fab-1"}]}'; fi ;;
  "rest --method get"*"/replicationProtectionContainers?"*) echo '{"value":[{"name":"cont-1"}]}' ;;
  # A deleted mapping is still listed once, as in Azure, which deletes it in the background.
  "rest --method get"*"/replicationProtectionContainerMappings?"*)
    if [ -f "$LOG/map-gone" ]; then echo '{"value":[]}'
    else [ -f "$LOG/map-deleting" ] && touch "$LOG/map-gone"; echo '{"value":[{"name":"map-1"}]}'; fi ;;
  "rest --method DELETE"*"/replicationProtectionContainerMappings/"*) touch "$LOG/map-deleting"; echo '{}' ;;
  "rest --method get"*) echo '{}' ;;
  "rest --method POST"*"/remove?"*)
    [ -f "$LOG/map-gone" ] || { echo "CannotUnregisterPairedCloudsPresent" >&2; exit 1; }
    touch "$LOG/fabric-gone"; echo '{}' ;;
  "rest --method"*) echo '{}' ;;
esac'''


def test_azure_cleanup_trial_deletes_migrated_servers_first_and_the_migrate_group_last(tmp_path):
    # Seen 6 Dec: the destroy fails while migrated servers sit in the subnets, and the Azure
    # Migrate group can't go while the appliance's fabric is registered.
    # Seen 11 Dec: the fabric can't go until its container mappings have finished deleting.
    project = _project(tmp_path, "azure")
    assert main(["handoff", str(project)]) == 0
    bodies = project / "handoff" / "azure-replicate"
    bodies.mkdir(exist_ok=True)
    for old in bodies.glob("*.json"):
        old.unlink()
    (bodies / "web-01.json").write_text(json.dumps({"properties": {"providerSpecificDetails": {
        "targetResourceGroupId": "/subscriptions/sub-1/resourceGroups/acme-rg", "targetVmName": "web-01"}}}))
    env, log = _fake_env(tmp_path, project, [])
    (tmp_path / "bin" / "az").write_text("#!/usr/bin/env bash\n" + AZ_CLEANUP_FAKE + "\n")
    (tmp_path / "bin" / "az").chmod(0o755)
    run = subprocess.run([str(project / "handoff" / "playbook.sh"), "--yes", "--migrate-rg", "mig-rg",
                          "cleanup-trial"], env=env, capture_output=True, text=True,
                         stdin=subprocess.DEVNULL, timeout=120)
    assert run.returncode == 0, run.stdout + run.stderr
    argv = (log / "argv").read_text()
    vm = "/subscriptions/sub-1/resourceGroups/acme-rg/providers/Microsoft.Compute/virtualMachines/web-01"
    order = [f"vm delete --ids {vm}", "network nic delete --ids /x/networkInterfaces/nic-1",
             "disk delete --ids /x/disks/osdisk-1", "tofu destroy",
             "rest --method DELETE", "replicationProtectionContainerMappings/map-1?",
             "rest --method POST", "replicationFabrics/fab-1/remove?", "group delete -n mig-rg"]
    for call in order:
        assert call in argv, call
    assert [argv.index(c) for c in order] == sorted(argv.index(c) for c in order)

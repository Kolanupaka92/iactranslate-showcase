# Excerpt from the migration playbook test suite (tests/test_playbook.py in the private repository).
# Shown: the fake cloud CLIs, the Google end-to-end test and the Azure cleanup-order test.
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


FAKES = {
    "tofu": r'''echo "tofu $*" >> "$LOG/argv"
case "$1" in output) cat "$OUTPUTS" ;; show) echo "Plan: 13 to add" ;; esac''',
    "iactranslate": r'''echo "iactranslate $*" >> "$LOG/argv"
exec "$PY" -c 'import sys; from iactranslate.cli import main; sys.exit(main(sys.argv[1:]))' "$@"''',
    "gcloud": r'''echo "gcloud $*" >> "$LOG/argv"
case "$*" in "auth print-access-token") echo tok ;; *"projects describe"*) echo 123 ;; esac''',
    "aws": r'''echo "aws $*" >> "$LOG/argv"
case "$*" in
  *"sts get-caller-identity"*Account*) echo 111122223333 ;;
  *"sts get-caller-identity"*) echo arn:aws:iam::111122223333:user/me ;;
  *describe-instances*) s="$*"; n="${s#*Values=}"; echo "i-${n%% *}" ;;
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

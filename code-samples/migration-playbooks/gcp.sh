# ---- Google Cloud: Migrate to Virtual Machines (MOP-GCP-M2VM, ADR 0117-0121) ----------------------
# Sign in first: `gcloud auth login`, and for an AWS source `aws login` (or any AWS profile).
PHASES=(preflight network prepare source replicate test cutover adopt finalize)
EXTRA_PHASES=(cleanup-trial)
CHECK_FIRST=(network prepare source replicate)  # test and cutover call launch_check themselves
SETTINGS='  --source aws|existing      where the servers are (default aws). Azure and VMware sources are added in
                             the console, then: --source existing --source-id <id>
  --aws-region <region>      AWS source: the region the servers run in
  --aws-profile <name>       AWS source: the profile to use (default: your current one)
  --source-id <id>           the Migrate to VMs source name (default: <project>-src)
  --skip-test yes            go from replication straight to cutover'

API=https://vmmigration.googleapis.com/v1
# OpenTofu's Google provider uses your gcloud sign-in, with a fresh token per call: one sign-in, and no
# separate `gcloud auth application-default login` (a token lasts an hour; a migration takes longer).
TF_BIN="$TF"
tfg() { GOOGLE_OAUTH_ACCESS_TOKEN="$(gcloud auth print-access-token)" "$TF_BIN" "$@"; }
TF=tfg
gproject() {
  if [ -f outputs.json ]; then py 'd["network_id"]["value"].split("/")[1]' < outputs.json
  else sed -n 's/^gcp_project *= *"\(.*\)"/\1/p' terraform.tfvars; fi
}
SRC_ID() { opt source-id "${PROJECT_NAME}-src"; }
SRC() { printf 'projects/%s/locations/%s/sources/%s' "$(gproject)" "$REGION" "$(SRC_ID)"; }
# gapi <method> <path or full name>: the VM Migration API with your gcloud sign-in. POST and PATCH send
# their body from standard input.
gapi() {
  local m=$1 u=$2; [[ "$u" == http* ]] || u="$API/$u"
  local args=(-sS -X "$m" -H "Authorization: Bearer $(gcloud auth print-access-token)")
  if [ "$m" = POST ] || [ "$m" = PATCH ]; then
    curl "${args[@]}" -H "Content-Type: application/json" --data-binary @- "$u"
  else curl "${args[@]}" "$u" < /dev/null; fi
}
awsc() { local p; p="$(opt aws-profile)"; aws ${p:+--profile "$p"} --region "$(must aws-region "the AWS region of the servers")" "$@"; }
mvm() { printf '%s/migratingVms/%s' "$(SRC)" "$1"; }

phase_preflight() {
  need gcloud "Google"; need curl "the VM Migration API"; need python3 "reading API answers"; need "$TF" "the network"
  gcloud auth print-access-token >/dev/null 2>&1 || die "not signed in to Google: run gcloud auth login"
  [ -n "$(gproject)" ] && [ "$(gproject)" != "REPLACE_ME_PROJECT_ID" ] || die "set gcp_project in terraform.tfvars"
  note "Google project $(gproject), region $REGION"
  if [ "$(opt source aws)" = aws ]; then
    need aws "the AWS source"
    awsc sts get-caller-identity --query Arn --output text >/dev/null || die "not signed in to AWS: run aws login"
    note "AWS account $(awsc sts get-caller-identity --query Account --output text), region $(opt aws-region)"
  fi
  local m n; for m in "${MACHINES[@]}"; do IFS='|' read -r n _ _ <<<"$m"; note "server $n"; done
  note "Health checks:"
  health
}
health() {
  local m n p t c cpus; p="$(gproject)"; cpus="$(mktemp)"
  if gcloud services list --enabled --project "$p" --filter=config.name=compute.googleapis.com --format='value(config.name)' \
       | grep -q compute; then ok "Compute Engine API is on"
  else fail "Compute Engine API is off in $p: gcloud services enable compute.googleapis.com --project $p"; fi
  for t in $(sizes); do
    c="$(gcloud compute machine-types describe "$t" --zone "$REGION-a" --project "$p" --format='value(guestCpus)' 2>/dev/null || true)"
    if [ -n "$c" ]; then ok "$t is offered in $REGION-a"; echo "$t $c" >> "$cpus"; else fail "$t isn't offered in $REGION-a"; echo "$t 0" >> "$cpus"; fi
  done
  # shellcheck disable=SC2046
  check_cpus "$(cpus_needed "$cpus")" $(gcloud compute regions describe "$REGION" --project "$p" --format=json \
    | py '" ".join(str(q[k]) for q in d["quotas"] if q["metric"]=="CPUS" for k in ("limit","usage"))')
  rm -f "$cpus"
  if [ "$(opt source aws)" = aws ]; then
    local id ids="" i st inst sys
    for m in "${MACHINES[@]}"; do IFS='|' read -r n _ _ <<<"$m"
      id="$(awsc ec2 describe-instances --filters "Name=tag:Name,Values=$n" "Name=instance-state-name,Values=running,stopped" \
            --query 'Reservations[].Instances[].InstanceId' --output text)"
      if [ -n "$id" ] && [ "$(wc -w <<<"$id")" -eq 1 ]; then ids="$ids $id"; else fail "need exactly one AWS server named $n, found: ${id:-none}"; fi
    done
    # shellcheck disable=SC2086
    [ -z "$ids" ] || while read -r i st inst sys; do
      if [ "$inst" = impaired ] || [ "$sys" = impaired ]; then fail "$i: AWS status checks impaired (instance $inst, system $sys)"
      elif [ "$st" != running ]; then warn "$i is $st"
      else ok "$i: running, status checks $inst/$sys"; fi
    done < <(awsc ec2 describe-instance-status --instance-ids $ids --include-all-instances \
               --query 'InstanceStatuses[].[InstanceId,InstanceState.Name,InstanceStatus.Status,SystemStatus.Status]' --output text)
  fi
  check_sources 0 0 0
  health_done
}

phase_prepare() {
  gcloud services enable vmmigration.googleapis.com --project "$(gproject)"
  [ ! -x handoff/gcp-grant-migrate-agent.sh ] || handoff/gcp-grant-migrate-agent.sh
}

# An AWS source: tag the servers, make a user limited to Google's documented policy, and give Google its
# key directly from AWS's answer (never on disk or a command line). The key is deleted in finalize.
AWS_POLICY='{"Version":"2012-10-17","Statement":[
 {"Effect":"Allow","Action":["ec2:DescribeInstances","ec2:DescribeVolumes","ec2:DescribeInstanceTypes","ec2:DescribeSnapshots","ec2:CreateTags","ec2:CreateSnapshots","ec2:StopInstances"],"Resource":"*"},
 {"Effect":"Allow","Action":["ebs:ListSnapshotBlocks","ebs:ListChangedBlocks","ebs:GetSnapshotBlock","ec2:DeleteSnapshot","ec2:DeleteTags"],"Resource":"*","Condition":{"StringEquals":{"aws:ResourceTag/m2vm-resource":"snapshot"}}}]}'
src_state() { gapi GET "$(SRC)" | py '(d.get("aws") or d.get("azure") or d.get("vmware") or {}).get("state") or d.get("error",{}).get("status")'; }
phase_source() {
  local kind; kind="$(opt source aws)"
  if [ "$kind" = existing ]; then
    [ "$(src_state)" = ACTIVE ] || die "source $(SRC_ID) is not Active in project $(gproject)"; return
  fi
  [ "$kind" = aws ] || die "a $kind source is added in the console (Migrate to Virtual Machines > Sources); then run with --source existing --source-id <id>"
  local m n id user="m2vm-${PROJECT_NAME}"
  for m in "${MACHINES[@]}"; do
    IFS='|' read -r n _ _ <<<"$m"
    id="$(awsc ec2 describe-instances --filters "Name=tag:Name,Values=$n" "Name=instance-state-name,Values=running,stopped" \
          --query 'Reservations[].Instances[].InstanceId' --output text)"
    [ -n "$id" ] && [ "$(wc -w <<<"$id")" -eq 1 ] || die "need exactly one AWS server named $n, found: ${id:-none}"
    awsc ec2 create-tags --resources "$id" --tags "Key=m2vm-migrate,Value=$PROJECT_NAME"
    note "$n = $id, tagged"
  done
  if [ "$(src_state)" = ACTIVE ]; then note "source $(SRC_ID) is already Active"; return; fi
  awsc iam get-user --user-name "$user" >/dev/null 2>&1 || awsc iam create-user --user-name "$user" \
    --tags Key=purpose,Value=iactranslate-m2vm >/dev/null
  awsc iam put-user-policy --user-name "$user" --policy-name google-m2vm-source --policy-document "$AWS_POLICY"
  remember "aws-user:$user"
  [ "$(awsc iam list-access-keys --user-name "$user" --query 'length(AccessKeyMetadata)' --output text)" = 0 ] \
    || die "$user already has an access key; delete it (aws iam delete-access-key) and run again"
  sleep "${IAM_WAIT:-10}"  # a new IAM user's policy takes a moment to apply
  awsc iam create-access-key --user-name "$user" --output json \
    | python3 -c 'import json,sys; k=json.load(sys.stdin)["AccessKey"]; print(json.dumps({"aws": {
        "awsRegion": sys.argv[1], "inventoryTagList": [{"key": "m2vm-migrate", "value": sys.argv[2]}],
        "accessKeyCreds": {"accessKeyId": k["AccessKeyId"], "secretAccessKey": k["SecretAccessKey"]}}}))' \
        "$(opt aws-region)" "$PROJECT_NAME" \
    | gapi POST "projects/$(gproject)/locations/$REGION/sources?sourceId=$(SRC_ID)" | py 'd.get("error",{}).get("message","created")'
  remember "source:$(SRC_ID)"
  is_active() { local s; s="$(src_state)"; [ "$s" != FAILED ] || die "the source failed: $(gapi GET "$(SRC)" | py 'd.get("aws",{}).get("error",{}).get("message")')"; [ "$s" = ACTIVE ]; }
  wait_until "source $(SRC_ID) to be Active" 30 30 is_active
}

phase_replicate() {
  local inv m n slug label vm st
  inv="$(gapi GET "$(SRC):fetchInventory?forceRefresh=true")"
  for m in "${MACHINES[@]}"; do
    IFS='|' read -r n slug label _ <<<"$m"
    st="$(gapi GET "$(mvm "$slug")" | py 'd.get("state","")')"
    if [ -z "$st" ]; then
      vm="$(py '[v["vmId"] for k,x in d.items() if k.endswith("Vms") for v in x.get("details",[]) if v.get("displayName")==a[0]]' "$n" <<<"$inv")"
      [ "$(py 'len(d)' <<<"$vm")" = 1 ] || die "the source lists $(py 'len(d)' <<<"$vm") servers named $n (need 1). Is it tagged and running?"
      py 'dict(d, sourceVmId=a[0])' "$(py 'd[0]' <<<"$vm")" < "handoff/migrating-vms/$label.json" \
        | gapi POST "$(SRC)/migratingVms?migratingVmId=$slug" >/dev/null
      created() { [ -n "$(gapi GET "$(mvm "$slug")" | py 'd.get("state","")')" ]; }
      wait_until "$slug to be created" 5 10 created
      st=READY
    fi
    [ "$st" != READY ] || gapi POST "$(mvm "$slug"):startMigration" <<<'{}' >/dev/null
    note "$n -> $slug: replicating"
  done
  synced() {
    local m slug all=0 line
    for m in "${MACHINES[@]}"; do
      IFS='|' read -r _ slug _ <<<"$m"
      line="$(gapi GET "$(mvm "$slug")" | py '"%s %s %s" % (d.get("state"), (d.get("lastSync") or {}).get("lastSyncTime","-"), (d.get("error") or {}).get("message","").replace(" ","_")[:200])')"
      case "$line" in *" "-" "*) all=1 ;; esac
      case "$line" in *" "*" "?*) die "$slug: ${line##* }" ;; esac
    done
    [ "$all" = 0 ]
  }
  wait_until "the first copies" 240 60 synced
  note "every server has finished its first copy"
}

job_state() { gapi GET "$1" | py '"%s %s" % (d.get("state"), (d.get("error") or {}).get("message","").replace(" ","_"))'; }
run_jobs() {  # run_jobs cloneJobs|cutoverJobs <id>: start one per server, wait for all
  local kind=$1 id=$2 m slug
  for m in "${MACHINES[@]}"; do IFS='|' read -r _ slug _ <<<"$m"
    gapi POST "$(mvm "$slug")/$kind?$( [ "$kind" = cloneJobs ] && echo cloneJobId || echo cutoverJobId)=$id" <<<'{}' >/dev/null; done
  all_done() {
    local m slug s ok=0
    for m in "${MACHINES[@]}"; do IFS='|' read -r _ slug _ <<<"$m"
      s="$(job_state "$(mvm "$slug")/$kind/$id")"
      case "$s" in SUCCEEDED*) ;; FAILED*|CANCELLED*) die "$slug $kind: ${s#* }" ;; *) ok=1 ;; esac
    done; [ "$ok" = 0 ]
  }
  wait_until "$kind $id" 120 30 all_done
}

phase_test() {
  [ -z "$(opt skip-test)" ] || { note "skipped (--skip-test)"; return; }
  launch_check
  run_jobs cloneJobs "test-$(date +%s)"
  local m slug
  for m in "${MACHINES[@]}"; do IFS='|' read -r _ slug _ <<<"$m"
    gcloud compute instances describe "$slug" --zone "$REGION-a" --project "$(gproject)" \
      --format="value(name,machineType.basename(),networkInterfaces[0].subnetwork.basename(),tags.items.list(),status)"
  done
  note "Test clones are running. Check them now (serial log: gcloud compute instances get-serial-port-output <name>)."
  confirm "Delete the test clones so the cutover can use their names?"
  for m in "${MACHINES[@]}"; do IFS='|' read -r _ slug _ <<<"$m"
    gcloud compute instances delete "$slug" --zone "$REGION-a" --project "$(gproject)" --quiet; done
}

phase_cutover() {
  launch_check
  confirm "Cutover stops each source server, copies it a last time and starts it on Google."
  run_jobs cutoverJobs "cutover-$(date +%s)"
}

phase_adopt() {
  GOOGLE_OAUTH_ACCESS_TOKEN="$(gcloud auth print-access-token)" TF="$TF_BIN" handoff/gcp-adopt-migrated.sh
  confirm "Apply the plan above (servers changed in place, load balancers built)?"
  "$TF" apply -input=false adopt.tfplan; rm -f adopt.tfplan
}

phase_finalize() {
  local m slug
  for m in "${MACHINES[@]}"; do IFS='|' read -r _ slug _ <<<"$m"
    gapi POST "$(mvm "$slug"):finalizeMigration" <<<'{}' >/dev/null; done
  finalized() { local m slug; for m in "${MACHINES[@]}"; do IFS='|' read -r _ slug _ <<<"$m"
    [ "$(gapi GET "$(mvm "$slug")" | py 'd.get("state")')" = FINALIZED ] || return 1; done; }
  wait_until "finalizing" 30 15 finalized
  for m in "${MACHINES[@]}"; do IFS='|' read -r _ slug _ <<<"$m"; gapi DELETE "$(mvm "$slug")" >/dev/null; done
  if known "source:$(SRC_ID)"; then
    gone() { [ "$(gapi GET "$(SRC)/migratingVms" | py 'len(d.get("migratingVms",[]))')" = 0 ]; }
    wait_until "the migration records to be deleted" 15 15 gone
    gapi DELETE "$(SRC)" >/dev/null; note "deleted source $(SRC_ID)"
  fi
  local u k; u="$(sed -n 's/^aws-user://p' "$STATE" | tail -1)"
  if [ -n "$u" ]; then
    for k in $(awsc iam list-access-keys --user-name "$u" --query 'AccessKeyMetadata[].AccessKeyId' --output text); do
      awsc iam delete-access-key --user-name "$u" --access-key-id "$k"; done
    awsc iam delete-user-policy --user-name "$u" --policy-name google-m2vm-source
    awsc iam delete-user --user-name "$u"; note "deleted AWS user $u and its key"
  fi
  note "The servers run on Google under OpenTofu. The AWS servers are stopped, not deleted: remove them when you are sure."
}

phase_cleanup_trial() {
  confirm "TRIAL ONLY: delete everything this project built on Google, migrated servers included."
  # shellcheck disable=SC2046
  "$TF" destroy -input=false -auto-approve $(grep -e '_data' handoff/exclude.args || true)
}

main "$@"

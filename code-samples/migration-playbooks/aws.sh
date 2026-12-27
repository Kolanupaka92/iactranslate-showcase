# ---- AWS: Application Migration Service (MOP-AWS-MGN, ADR 0111, 0113, 0121) ----------------------
# Sign in first: `aws login` (or any profile with administrator rights in the target account).
# Tests and cutovers launch servers, which needs a Paid plan (KI-123).
PHASES=(preflight network mgn-setup import agents replicate test cutover finalize)
EXTRA_PHASES=(cleanup-trial)
CHECK_FIRST=(network mgn-setup import agents)  # test and cutover call launch_check themselves
SETTINGS='  --profile <name>        AWS profile for the target account (default: your current one)
  --source ssh|manual     how the agent reaches each source server (default ssh)
  --hosts <file>          ssh: one line per server: <inventory name> <address> <ssh user>
  --staging-subnet <id>   where MGN puts its replication servers (default: the first planned public subnet)
  --skip-test yes         go from replication straight to cutover'

awsc() { local p; p="$(opt profile)"; aws ${p:+--profile "$p"} --region "$REGION" "$@"; }
# OpenTofu can't read every kind of CLI sign-in (an `aws login` session, for one), so each call gets
# short-lived keys from the CLI, in a subshell's environment only: never on a command line or on disk.
TF_BIN="$TF"
tfa() { ( eval "$(awsc configure export-credentials --format env)" && "$TF_BIN" "$@" ); }
TF=tfa
ACCOUNT() { awsc sts get-caller-identity --query Account --output text; }
BUCKET() { printf 'iactranslate-mgn-%s-%s' "$(ACCOUNT)" "$REGION"; }
INSTALL_ROLE=iactranslate-mgn-agent-install
ids() {  # MGN's source server IDs, in MACHINES order
  local m n all; all="$(awsc mgn describe-source-servers --filters '{}' --output json)"
  for m in "${MACHINES[@]}"; do IFS='|' read -r n _ _ <<<"$m"
    py '([s["sourceServerID"] for s in d["items"] if s.get("userProvidedID")==a[0] and not s.get("isArchived")] or [""])[0]' "$n" <<<"$all"
  done
}
states() { awsc mgn describe-source-servers --filters '{}' --output json \
  | py '" ".join(sorted({s["lifeCycle"]["state"] for s in d["items"] if s.get("userProvidedID") in a and not s.get("isArchived")}))' \
    $(for m in "${MACHINES[@]}"; do IFS='|' read -r n _ _ <<<"$m"; printf '%s ' "$n"; done); }
all_in() { [ "$(states)" = "$1" ]; }
job_done() {  # job_done <job id>: COMPLETED and every server launched
  local j; j="$(awsc mgn describe-jobs --filters "{\"jobIDs\":[\"$1\"]}" --output json)"
  case "$(py 'd["items"][0]["status"]' <<<"$j")" in
    COMPLETED) [ "$(py 'all(s.get("launchStatus")=="LAUNCHED" for s in d["items"][0].get("participatingServers",[]))' <<<"$j")" = True ] \
                 || die "job $1 finished but not every server launched: aws mgn describe-job-log-items --job-id $1" ;;
    *) return 1 ;;
  esac
}

phase_preflight() {
  need aws "AWS"; need python3 "reading API answers"; need "$TF" "the network"
  awsc sts get-caller-identity --query Arn --output text >/dev/null 2>&1 || die "not signed in to AWS: run aws login"
  note "account $(ACCOUNT), region $REGION"
  local plan; plan="$(awsc freetier get-account-plan-state --query accountPlanType --output text 2>/dev/null || true)"
  [ "$plan" != FREE ] || note "This account is on the Free plan: MGN replicates, but tests and cutover need a Paid plan (KI-123)."
  if [ "$(opt source ssh)" = ssh ]; then
    local hosts; hosts="$(must hosts "a file of '<name> <address> <ssh user>' lines, one per server")"
    local m n rc; for m in "${MACHINES[@]}"; do IFS='|' read -r n _ _ <<<"$m"
      rc=0; host_of "$n" "$hosts" >/dev/null || rc=$?
      [ "$rc" != 1 ] || die "$hosts has no line for $n"; done
  fi
  note "Health checks:"
  health
}
health() {
  local t types offered cpus; types="$(sizes | tr '\n' ' ')"
  offered="$(awsc ec2 describe-instance-type-offerings --filters "Name=instance-type,Values=$(tr ' ' , <<<"${types% }")" \
             --query 'InstanceTypeOfferings[].InstanceType' --output text)"
  for t in $types; do
    if grep -qw -- "$t" <<<"$offered"; then ok "$t is offered in $REGION"; else fail "$t isn't offered in $REGION"; fi
  done
  # Standard On-Demand vCPUs (A, C, D, H, I, M, R, T, Z): the planned servers plus one replication server.
  cpus="$(mktemp)"
  # shellcheck disable=SC2086
  awsc ec2 describe-instance-types --instance-types $types --query 'InstanceTypes[].[InstanceType,VCpuInfo.DefaultVCpus]' --output text > "$cpus"
  check_cpus "$(( $(cpus_needed "$cpus") + 2 ))" \
    "$(awsc service-quotas get-service-quota --service-code ec2 --quota-code L-1216C47A --query Quota.Value --output text)" \
    "$(awsc ec2 describe-instances --filters Name=instance-state-name,Values=pending,running \
         --query 'Reservations[].Instances[].[CpuOptions.CoreCount,CpuOptions.ThreadsPerCore]' --output text | awk '{t+=$1*$2} END{print t+0}')"
  rm -f "$cpus"
  # The agent needs 2 GB on / (Windows: the Program Files (x86) drive), 1 GB on /tmp, 300 MB of free
  # memory and TCP 443 to MGN's endpoint (MGN installation requirements).
  [ "$LAUNCH" = 0 ] && [ "$(opt source ssh)" = ssh ] && check_sources 2 1 300 "mgn.$REGION.amazonaws.com:443" || check_sources 0 0 0
  health_done
}

# MGN's service roles, as its console makes them. `initialize-service` alone leaves them out (KI-121).
mgn_roles() {
  local ec2='{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Service":"ec2.amazonaws.com"},"Action":"sts:AssumeRole"}]}'
  local mgn='{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Service":"mgn.amazonaws.com"},"Action":["sts:AssumeRole","sts:SetSourceIdentity"]}]}'
  local agent='{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Service":"mgn.amazonaws.com"},"Action":["sts:AssumeRole","sts:SetSourceIdentity"],"Condition":{"StringLike":{"sts:SourceIdentity":"s-*"}}}]}'
  local r trust pols p name
  while IFS='|' read -r r trust pols; do
    name="AWSApplicationMigration$r"
    if ! awsc iam get-role --role-name "$name" >/dev/null 2>&1; then
      awsc iam create-role --path /service-role/ --role-name "$name" --assume-role-policy-document "${!trust}" >/dev/null
      note "created role $name"
      remember "mgnrole:$name"
    fi
    for p in $pols; do awsc iam attach-role-policy --role-name "$name" --policy-arn "arn:aws:iam::aws:policy/$p"; done
    if [ "$trust" = ec2 ]; then
      awsc iam get-instance-profile --instance-profile-name "$name" >/dev/null 2>&1 \
        || awsc iam create-instance-profile --path /service-role/ --instance-profile-name "$name" >/dev/null
      [ "$(awsc iam get-instance-profile --instance-profile-name "$name" --query 'length(InstanceProfile.Roles)' --output text)" != 0 ] \
        || awsc iam add-role-to-instance-profile --instance-profile-name "$name" --role-name "$name"
    fi
  done <<'EOF'
ReplicationServerRole|ec2|service-role/AWSApplicationMigrationReplicationServerPolicy
ConversionServerRole|ec2|service-role/AWSApplicationMigrationConversionServerPolicy
LaunchInstanceWithSsmRole|ec2|AmazonSSMManagedInstanceCore
LaunchInstanceWithDrsRole|ec2|AmazonSSMManagedInstanceCore service-role/AWSElasticDisasterRecoveryEc2InstancePolicy
MGHRole|mgn|service-role/AWSApplicationMigrationMGHAccess
AgentRole|agent|service-role/AWSApplicationMigrationAgentPolicy_v2
EOF
}

phase_mgn_setup() {
  awsc mgn initialize-service >/dev/null 2>&1 || true
  if ! awsc mgn list-waves >/dev/null 2>&1; then
    mgn_roles; sleep 10
    awsc mgn initialize-service >/dev/null 2>&1 || true
  fi
  # MGN answers "Account not initialized" until a replication template exists (KI-121), so this comes
  # before waiting for it.
  local t n=0; t="$(awsc mgn describe-replication-configuration-templates --output json 2>/dev/null)" \
    && n="$(py 'len(d["items"])' <<<"$t")"
  if [ "$n" = 0 ]; then
    local subnet; subnet="$(opt staging-subnet "$(py '[v for k,v in sorted(d["subnet_ids"]["value"].items()) if "public" in k][0]' < outputs.json)")"
    awsc mgn create-replication-configuration-template --staging-area-subnet-id "$subnet" \
      --associate-default-security-group --replication-servers-security-groups-ids '[]' \
      --replication-server-instance-type t3.small --no-use-dedicated-replication-server \
      --default-large-staging-disk-type GP3 --ebs-encryption DEFAULT --bandwidth-throttling 0 \
      --data-plane-routing PUBLIC_IP --create-public-ip --staging-area-tags '{"MigratedBy":"iactranslate"}' >/dev/null
    note "replication template created, staging in $subnet"
  fi
  ready() { awsc mgn list-waves >/dev/null 2>&1; }
  wait_until "MGN to initialize" 5 15 ready
}

phase_import() {
  local b; b="$(BUCKET)"
  if ! awsc s3api head-bucket --bucket "$b" >/dev/null 2>&1; then
    if [ "$REGION" = us-east-1 ]; then awsc s3api create-bucket --bucket "$b" >/dev/null
    else awsc s3api create-bucket --bucket "$b" --create-bucket-configuration "LocationConstraint=$REGION" >/dev/null; fi
    awsc s3api put-public-access-block --bucket "$b" --public-access-block-configuration \
      BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true
    remember "bucket:$b"
  fi
  awsc s3 cp handoff/mgn-import.csv "s3://$b/mgn-import.csv" >/dev/null
  local id; id="$(awsc mgn start-import --s3-bucket-source "s3Bucket=$b,s3Key=mgn-import.csv,s3BucketOwner=$(ACCOUNT)" \
    --query importTask.importID --output text)"
  imported() { local s; s="$(awsc mgn list-imports --filters "{\"importIDs\":[\"$id\"]}" --query 'items[0].status' --output text)"
    [ "$s" != FAILED ] || { awsc mgn list-import-errors --import-id "$id" --output table; die "the import failed (KI-120)"; }
    [ "$s" = SUCCEEDED ]; }
  wait_until "the MGN import" 15 10 imported
  local n=0 i; for i in $(ids); do [ -n "$i" ] && n=$((n+1)); done
  [ "$n" = "${#MACHINES[@]}" ] || die "MGN lists $n of ${#MACHINES[@]} servers after the import"
}

# The agent's credentials: a role allowed only to install it, assumed for an hour, passed to each server
# on standard input (KI-122). They exist on the source only while the installer runs.
install_creds() {
  if ! awsc iam get-role --role-name "$INSTALL_ROLE" >/dev/null 2>&1; then
    awsc iam create-role --role-name "$INSTALL_ROLE" --max-session-duration 3600 --assume-role-policy-document \
      "{\"Version\":\"2012-10-17\",\"Statement\":[{\"Effect\":\"Allow\",\"Principal\":{\"AWS\":\"arn:aws:iam::$(ACCOUNT):root\"},\"Action\":\"sts:AssumeRole\"}]}" >/dev/null
    awsc iam attach-role-policy --role-name "$INSTALL_ROLE" \
      --policy-arn arn:aws:iam::aws:policy/AWSApplicationMigrationAgentInstallationPolicy
    remember "role:$INSTALL_ROLE"; sleep 15
  fi
  awsc sts assume-role --role-arn "arn:aws:iam::$(ACCOUNT):role/$INSTALL_ROLE" --role-session-name iactranslate-agent \
    --duration-seconds 3600 --query 'Credentials.[AccessKeyId,SecretAccessKey,SessionToken]' --output text | tr '\t' '\n'
}
phase_agents() {
  local how m n os url="https://aws-application-migration-service-$REGION.s3.$REGION.amazonaws.com/latest/linux/aws-replication-installer-init"
  how="$(opt source ssh)"
  for m in "${MACHINES[@]}"; do IFS='|' read -r n _ _ os _ <<<"$m"
    if [ "$how" = manual ] || [ "$os" = windows ]; then
      note "$n: install the agent by hand with --region $REGION --user-provided-id \"$n\" (MOP-AWS-MGN step 4)."
      continue
    fi
    local at host user; at="$(host_of "$n" "$(opt hosts)")" || die "$n needs exactly one line in $(opt hosts)"
    read -r host user <<<"$at"
    note "$n: installing the agent over ssh as $user@$host (about 20 minutes)"
    { install_creds; } | ssh -o BatchMode=yes "$user@$host" "set -e; read -r K; read -r S; read -r T
      curl -fsSLo /tmp/aws-replication-installer-init '$url'; chmod +x /tmp/aws-replication-installer-init
      sudo /tmp/aws-replication-installer-init --region $REGION --aws-access-key-id \"\$K\" --aws-secret-access-key \"\$S\" \
        --aws-session-token \"\$T\" --user-provided-id '$n' --no-prompt; rm -f /tmp/aws-replication-installer-init"
  done
  joined() { local all; all="$(awsc mgn describe-source-servers --filters '{}' --output json)"
    for m in "${MACHINES[@]}"; do IFS='|' read -r n _ _ <<<"$m"
      [ "$(py 'any(s.get("userProvidedID")==a[0] and s.get("sourceProperties",{}).get("identificationHints") for s in d["items"])' "$n" <<<"$all")" = True ] || return 1
    done; }
  wait_until "every agent to join its imported server" 180 60 joined
}

phase_replicate() { wait_until "replication (READY_FOR_TEST)" 480 60 all_in READY_FOR_TEST; }

phase_test() {
  local i
  if [ -n "$(opt skip-test)" ]; then
    for i in $(ids); do awsc mgn change-server-life-cycle-state --source-server-id "$i" --life-cycle state=READY_FOR_CUTOVER >/dev/null; done
    note "skipped (--skip-test)"; return
  fi
  launch_check
  local job; job="$(awsc mgn start-test --source-server-ids $(ids) --query job.jobID --output text)"
  wait_until "the test launch" 90 30 job_done "$job"
  awsc ec2 describe-instances --filters "Name=tag:AWSApplicationMigrationServiceManaged,Values=mgn.amazonaws.com" \
    "Name=instance-state-name,Values=running" --query 'Reservations[].Instances[].[Tags[?Key==`Name`]|[0].Value,InstanceType,SubnetId,SecurityGroups[0].GroupId]' --output table
  note "Test servers are running. Check size, subnet, security group and that they boot."
  confirm "Mark the test good and terminate the test servers?"
  for i in $(ids); do awsc mgn change-server-life-cycle-state --source-server-id "$i" --life-cycle state=READY_FOR_CUTOVER >/dev/null; done
  awsc mgn terminate-target-instances --source-server-ids $(ids) >/dev/null
}

phase_cutover() {
  launch_check
  confirm "Cutover launches each server for real from its latest copy. Stop writes on the sources first."
  local job; job="$(awsc mgn start-cutover --source-server-ids $(ids) --query job.jobID --output text)"
  wait_until "the cutover launch" 90 30 job_done "$job"
  confirm "Servers are running in AWS. Finalize (stops replication from the sources)?"
  local i; for i in $(ids); do awsc mgn finalize-cutover --source-server-id "$i" >/dev/null; done
  wait_until "finalize" 30 30 all_in CUTOVER
}

# What this playbook made for itself: the agent-install role, the import bucket, and MGN's service roles
# if it had to make them. Safe to run twice.
drop_own() {
  local r b p
  for r in "$INSTALL_ROLE" $(sed -n 's/^mgnrole://p' "$STATE"); do
    [ "$r" = "$INSTALL_ROLE" ] && ! known "role:$INSTALL_ROLE" && continue
    awsc iam get-role --role-name "$r" >/dev/null 2>&1 || continue
    for p in $(awsc iam list-attached-role-policies --role-name "$r" --query 'AttachedPolicies[].PolicyArn' --output text); do
      awsc iam detach-role-policy --role-name "$r" --policy-arn "$p"; done
    for p in $(awsc iam list-instance-profiles-for-role --role-name "$r" --query 'InstanceProfiles[].InstanceProfileName' --output text); do
      awsc iam remove-role-from-instance-profile --instance-profile-name "$p" --role-name "$r"
      awsc iam delete-instance-profile --instance-profile-name "$p"; done
    awsc iam delete-role --role-name "$r"; note "deleted role $r"
  done
  # Setting MGN up makes a 1 GB base volume and snapshot outside any network; they go with it when
  # this playbook was the one that set it up (seen 6 Dec: the snapshot was left).
  if grep -q '^mgnrole:' "$STATE" 2>/dev/null; then
    for p in $(awsc ec2 describe-snapshots --owner-ids self --filters "Name=tag:AWSApplicationMigrationServiceManaged,Values=mgn.amazonaws.com" \
               "Name=tag:Name,Values=AWS Application Migration Service Base Snapshot" --query 'Snapshots[].SnapshotId' --output text); do
      awsc ec2 delete-snapshot --snapshot-id "$p"; note "deleted MGN's base snapshot $p"; done
    for p in $(awsc ec2 describe-volumes --filters "Name=tag:AWSApplicationMigrationServiceManaged,Values=mgn.amazonaws.com" \
               "Name=tag:Name,Values=AWS Application Migration Service Base Volume" "Name=status,Values=available" --query 'Volumes[].VolumeId' --output text); do
      awsc ec2 delete-volume --volume-id "$p"; note "deleted MGN's base volume $p"; done
  fi
  b="$(sed -n 's/^bucket://p' "$STATE" | tail -1)"
  if [ -n "$b" ] && awsc s3api head-bucket --bucket "$b" >/dev/null 2>&1; then
    awsc s3 rb "s3://$b" --force >/dev/null; note "deleted bucket $b"; fi
}

phase_finalize() {
  local i; for i in $(ids); do awsc mgn mark-as-archived --source-server-id "$i" >/dev/null; done
  drop_own
  note "Bring the new servers under OpenTofu with MOP-AWS-ADOPT, then uninstall the agent from the sources."
}

# Everything MGN made for this project, so a trial stopped at any phase leaves nothing behind and the
# network can be deleted (KI-141). Only this project's servers, names and network are touched.
mgn_teardown() {
  local vpc subnets all sids i j
  vpc="$(py 'd["vpc_id"]["value"]' < outputs.json)"
  subnets="$(py '" ".join(d["subnet_ids"]["value"].values())' < outputs.json)"
  if awsc mgn list-waves >/dev/null 2>&1; then
    all="$(awsc mgn describe-source-servers --filters '{}' --output json)"
    sids="$(py '" ".join(s["sourceServerID"] for s in d["items"] if s.get("userProvidedID") in a)' \
      $(for m in "${MACHINES[@]}"; do IFS='|' read -r n _ _ <<<"$m"; printf '%s ' "$n"; done) <<<"$all")"
    for i in $sids; do
      awsc mgn disconnect-from-service --source-server-id "$i" >/dev/null 2>&1 || true
      awsc mgn delete-source-server --source-server-id "$i" >/dev/null; note "deleted MGN server $i"
    done
    # The application and wave the import made, by the names in its file.
    local col id name
    for col in app wave; do
      while IFS= read -r name; do
        if [ "$col" = app ]; then
          id="$(awsc mgn list-applications --filters '{}' --output json | py '" ".join(x["applicationID"] for x in d["items"] if x["name"]==a[0])' "$name")"
          for j in $id; do awsc mgn delete-application --application-id "$j" >/dev/null; note "deleted MGN application $name"; done
        else
          id="$(awsc mgn list-waves --filters '{}' --output json | py '" ".join(x["waveID"] for x in d["items"] if x["name"]==a[0])' "$name")"
          for j in $id; do awsc mgn delete-wave --wave-id "$j" >/dev/null; note "deleted MGN wave $name"; done
        fi
      done < <(python3 -c 'import csv,sys; print("\n".join(sorted({r["mgn:%s:name" % sys.argv[1]] for r in csv.DictReader(open(sys.argv[2]))})))' \
               "$col" handoff/mgn-import.csv)
    done
    for j in $(awsc mgn describe-replication-configuration-templates --output json \
               | py '" ".join(t["replicationConfigurationTemplateID"] for t in d["items"] if t.get("stagingAreaSubnetId") in a)' $subnets); do
      awsc mgn delete-replication-configuration-template --replication-configuration-template-id "$j" >/dev/null
      note "deleted the replication template"
    done
    for i in $sids; do
      for j in $(awsc ec2 describe-launch-templates --query "LaunchTemplates[?contains(LaunchTemplateName, '$i')].LaunchTemplateId" --output text); do
        awsc ec2 delete-launch-template --launch-template-id "$j" >/dev/null; done
    done
  fi
  # MGN's own servers in this network, and the staging disks that outlive them.
  local servers vols
  servers="$(awsc ec2 describe-instances --filters "Name=vpc-id,Values=$vpc" \
    "Name=tag:Name,Values=AWS Application Migration Service Replication Server,AWS Application Migration Service Conversion Server" \
    "Name=instance-state-name,Values=pending,running,stopping,stopped" --query 'Reservations[].Instances[].InstanceId' --output text)"
  if [ -n "$servers" ]; then
    vols="$(awsc ec2 describe-instances --instance-ids $servers --query 'Reservations[].Instances[].BlockDeviceMappings[].Ebs.VolumeId' --output text)"
    awsc ec2 terminate-instances --instance-ids $servers >/dev/null; note "terminating MGN's servers: $servers"
    gone() { [ -z "$(awsc ec2 describe-instances --instance-ids $servers --filters Name=instance-state-name,Values=pending,running,stopping,stopped,shutting-down --query 'Reservations[].Instances[].InstanceId' --output text)" ]; }
    wait_until "MGN's servers to terminate" 10 15 gone
    for j in $vols; do
      for i in $(awsc ec2 describe-snapshots --owner-ids self --filters "Name=volume-id,Values=$j" --query 'Snapshots[].SnapshotId' --output text); do
        awsc ec2 delete-snapshot --snapshot-id "$i"; done
      awsc ec2 delete-volume --volume-id "$j" 2>/dev/null || true   # gone already if it went with its server
    done
    note "deleted MGN's staging disks"
  fi
  for j in $(awsc ec2 describe-security-groups --filters "Name=vpc-id,Values=$vpc" \
             "Name=group-name,Values=AWS Application Migration Service default Replication Server Security Group" \
             --query 'SecurityGroups[].GroupId' --output text); do
    awsc ec2 delete-security-group --group-id "$j"; note "deleted MGN's security group"
  done
}

phase_cleanup_trial() {
  confirm "TRIAL ONLY: delete MGN's records and servers for this project, then the network. Terminate the migrated servers first (they aren't in its state)."
  [ ! -f outputs.json ] || mgn_teardown
  drop_own
  # shellcheck disable=SC2046
  "$TF" destroy -input=false -auto-approve $(cat handoff/exclude.args)
}

main "$@"

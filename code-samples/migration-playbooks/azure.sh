# ---- Azure: Azure Migrate, agent-based (MOP-AZ-MIGRATE, ADR 0114, 0118, 0121) ---------------------
# Sign in first: `az login` and `az account set --subscription <id>`.
# The project phase makes the Azure Migrate project, its vault and cache, and the appliance's key.
# One step can't be scripted: the replication appliance runs on the source side and is signed in to
# Azure in a browser. The appliance phase prints what to do and waits until Azure sees it.
PHASES=(preflight network project appliance replicate test cutover finalize)
EXTRA_PHASES=(cleanup-trial)
CHECK_FIRST=(network project appliance replicate)  # test and cutover call launch_check themselves
SETTINGS='  --migrate-rg <group>    resource group for the Azure Migrate project (required; made if missing)
  --migrate-project <n>   the project (default: <project>-migrate; an existing one is reused)
  --vault <name>          its Recovery Services vault (default: <project>-MigrateVault)
  --credential <name>     friendly name of the server credential added on the appliance (required)
  --windows-credential <name>  the Windows administrator credential, when servers are Windows and Linux (KI-146)
  --skip-test yes         go from replication straight to cutover'

ARM=https://management.azure.com
SR_API=2025-01-01
arm() {  # arm <method> <path> [json body]: nothing secret goes through here
  if [ "$1" = GET ]; then az rest --method get --url "$ARM$2" -o json
  else local b="${3:-}"; [ -n "$b" ] || b='{}'
       az rest --method "$1" --url "$ARM$2" --headers Content-Type=application/json --body "$b" -o json; fi
}
slug() { printf '%s' "$1" | tr -c 'A-Za-z0-9-' '-'; }
project_name() { opt migrate-project "$(slug "$PROJECT_NAME")-migrate"; }
vault_name() { opt vault "$(slug "$PROJECT_NAME")-MigrateVault"; }
group() { printf '/subscriptions/%s/resourceGroups/%s' "$(az account show --query id -o tsv)" \
  "$(must migrate-rg "the Azure Migrate project's resource group")"; }
vault() { printf '%s/providers/Microsoft.RecoveryServices/vaults/%s' "$(group)" "$(vault_name)"; }
container() {
  local v f c; v="$(vault)"
  f="$(arm GET "$v/replicationFabrics?api-version=$SR_API" | py '([x["name"] for x in d["value"] if x["properties"].get("customDetails",{}).get("instanceType")=="InMageRcm"] or [""])[0]')"
  [ -n "$f" ] || return 1
  c="$(arm GET "$v/replicationFabrics/$f/replicationProtectionContainers?api-version=$SR_API" | py '(d["value"] or [{"name":""}])[0]["name"]')"
  [ -n "$c" ] && printf '%s/replicationFabrics/%s/replicationProtectionContainers/%s' "$v" "$f" "$c"
}
items() { local b; for b in handoff/azure-replicate/*.json; do basename "$b" .json; done; }
item() { printf '%s/replicationProtectedItems/%s' "$(container)" "$1"; }
# Wait until every replicated server allows an operation (Azure lists what each may do next).
allowed() { local i; for i in $(items); do
  arm GET "$(item "$i")?api-version=$SR_API" | py 'a[0] in d["properties"].get("allowedOperations",[])' "$1" | grep -qx True || return 1
done; }
each() {  # each <operation> <json body>: POST it for every replicated server
  local i; for i in $(items); do arm POST "$(item "$i")/$1?api-version=$SR_API" "$2" >/dev/null; note "$1: $i"; done; }

phase_preflight() {
  need az "Azure"; need python3 "reading API answers"; need "$TF" "the network"
  az account show --query name -o tsv >/dev/null 2>&1 || die "not signed in to Azure: run az login"
  note "subscription $(az account show --query name -o tsv), location $REGION"
  must migrate-rg "the Azure Migrate project's resource group (made by the project phase)" >/dev/null
  must credential "the appliance's server credential name" >/dev/null
  note "Health checks:"
  health
}
health() {
  local p st t r cpus; cpus="$(mktemp)"
  for p in Microsoft.Migrate Microsoft.OffAzure Microsoft.RecoveryServices Microsoft.Compute Microsoft.Network Microsoft.Storage; do
    st="$(az provider show -n "$p" --query registrationState -o tsv 2>/dev/null || true)"
    if [ "$st" = Registered ]; then ok "$p is registered"; else fail "$p is ${st:-unknown}: az provider register -n $p"; fi
  done
  for t in $(sizes); do
    r="$(az vm list-skus -l "$REGION" --size "$t" --resource-type virtualMachines -o json | py '(lambda s: "missing" if not s
  else "restricted" if any(r.get("type") == "Location" for r in s[0].get("restrictions") or [])
  else next((c["value"] for c in s[0].get("capabilities", []) if c["name"] == "vCPUs"), "0"))(
  [x for x in d if x["name"].lower() == a[0].lower()])' "$t")"
    case "$r" in
      missing) fail "$t isn't offered in $REGION"; echo "$t 0" >> "$cpus" ;;
      restricted) fail "$t is restricted for this subscription in $REGION"; echo "$t 0" >> "$cpus" ;;
      *) ok "$t is offered in $REGION"; echo "$t $r" >> "$cpus" ;;
    esac
  done
  # shellcheck disable=SC2046
  check_cpus "$(cpus_needed "$cpus")" $(az vm list-usage -l "$REGION" -o json \
    | py '" ".join(str(u[k]) for u in d if u["name"]["value"]=="cores" for k in ("limit","currentValue"))')
  rm -f "$cpus"
  check_sources 0 0 0
  health_done
}

# What the portal's Discover > "Physical or other" > Create resources makes. The appliance makes the
# rest itself when it registers: its server site, fabric, key vault and the links between them.
phase_project() {
  local g p v sol a
  g="$(group)"; p="$g/providers/Microsoft.Migrate/migrateProjects/$(project_name)"; v="$(vault)"
  sol="$p/solutions/Servers-Discovery-ServerDiscovery"
  exists() { arm GET "$1?api-version=$2" >/dev/null 2>&1; }
  az group show -n "$(opt migrate-rg)" -o none 2>/dev/null || az group create -n "$(opt migrate-rg)" -l "$REGION" -o none
  # Each is made only if missing: a PUT over the vault would drop the identity replication adds (KI-130).
  exists "$p" 2020-05-01 || arm PUT "$p?api-version=2020-05-01" "{\"location\":\"$REGION\",\"properties\":{}}" >/dev/null
  exists "$v" 2024-04-01 || arm PUT "$v?api-version=2024-04-01" \
    "{\"location\":\"$REGION\",\"sku\":{\"name\":\"Standard\"},\"properties\":{\"publicNetworkAccess\":\"Enabled\"}}" >/dev/null
  exists "$sol" 2020-05-01 || arm PUT "$sol?api-version=2020-05-01" \
    '{"properties":{"tool":"ServerDiscovery","purpose":"Discovery","goal":"Servers","status":"Active"}}' >/dev/null
  exists "$p/solutions/Servers-Migration-ServerMigration" 2020-05-01 || arm PUT \
    "$p/solutions/Servers-Migration-ServerMigration?api-version=2020-05-01" \
    "{\"properties\":{\"tool\":\"ServerMigration\",\"purpose\":\"Migration\",\"goal\":\"Servers\",\"status\":\"Active\",\"details\":{\"extendedDetails\":{\"vaultId\":\"$v\"}}}}" >/dev/null
  # Replication's cache. Key access off, as the portal's: the vault writes as its identity (KI-130).
  if [ -z "$(az storage account list -g "$(opt migrate-rg)" --query '[0].name' -o tsv)" ]; then
    a="migcache$(python3 -c 'import hashlib,sys; print(hashlib.sha1(sys.argv[1].encode()).hexdigest()[:12])' "$g")"
    az storage account create -n "$a" -g "$(opt migrate-rg)" -l "$REGION" --sku Standard_LRS --kind StorageV2 \
      --allow-shared-key-access false --allow-blob-public-access false --min-tls-version TLS1_2 -o none
  fi
  # The registration key the portal shows: cloud; tenant; vault; subscription name; location; discovery
  # solution, separated by ';' (read by the appliance's ConfigurationHelper). It holds no secret.
  printf 'public;%s;%s;%s;%s;%s\n' "$(az account show --query tenantId -o tsv)" "$v" \
    "$(az account show --query name -o tsv)" "$REGION" "$sol" > handoff/azure-appliance.key
  note "project $(project_name), vault $(vault_name) in $(opt migrate-rg)"
  note "registration key for the appliance, in handoff/azure-appliance.key:"
  note "$(cat handoff/azure-appliance.key)"
}

phase_appliance() {
  if container >/dev/null 2>&1; then note "the replication appliance is registered"; else
    cat <<EOF
   By hand, once (MOP-AZ-MIGRATE steps 1, 4 to 6; about an hour):
   1. Each source server: an OS on Microsoft's list, the Azure Linux agent installed (KI-131).
   2. The registration key, from the project phase (handoff/azure-appliance.key):
      $(cat handoff/azure-appliance.key 2>/dev/null || echo "run the project phase first")
   3. A Windows Server 2022 appliance with 8 cores, 16 GB, 600 GB free, reaching every source on
      443 and 9443. Run Microsoft's DRInstaller.ps1 on it, then https://localhost:44368: paste the key,
      a name of 14 characters at most, and sign in (KI-125 to 128).
   4. Add credential '$(opt credential)'$([ -z "$(opt windows-credential)" ] || echo " (Linux) and '$(opt windows-credential)' (Windows)"), and each
      server below by address with its credential, until all are Validated.
EOF
    local m n; for m in "${MACHINES[@]}"; do IFS='|' read -r n _ _ <<<"$m"; note "   - $n"; done
    note "Waiting for the appliance to register (checked every minute; Ctrl-C and run again any time)."
    registered() { container >/dev/null; }
    wait_until "the replication appliance" 720 60 registered
  fi
  discovered() {
    local site m n; site="$(az resource list -g "$(opt migrate-rg)" --resource-type Microsoft.OffAzure/serverSites --query "[0].id" -o tsv)"
    [ -n "$site" ] || return 1
    # The site answers 500 now and then while the appliance is busy: just try again next minute.
    local j names; j="$(arm GET "$site/machines?api-version=2023-06-06" 2>/dev/null)" || return 1
    names="$(py '"\n".join(x["properties"].get("displayName","") for x in d.get("value",[]))' <<<"$j")"
    for m in "${MACHINES[@]}"; do IFS='|' read -r n _ _ <<<"$m"; grep -qxF "$n" <<<"$names" || return 1; done
  }
  wait_until "every server to be discovered by the appliance" 120 60 discovered
  note "all servers discovered"
}

phase_replicate() {
  local w; w="$(opt windows-credential)"
  handoff/azure-replicate.sh "$(opt migrate-rg)" "$(vault_name)" "$(opt credential)" ${w:+--windows-credential "$w"}
  protected() { local i; for i in $(items); do
    [ "$(arm GET "$(item "$i")?api-version=$SR_API" | py 'd["properties"].get("protectionState")')" = Protected ] || return 1; done; }
  wait_until "replication (Protected)" 480 60 protected
}

phase_test() {
  [ -z "$(opt skip-test)" ] || { note "skipped (--skip-test)"; return; }
  local vnet; vnet="$(py 'd["vnet_id"]["value"]' < outputs.json)"
  # Run again after stopping at the check below: the test servers are up, so go straight to the check.
  if allowed TestFailoverCleanup; then note "a test migration is already running"; else
  launch_check
  each testFailover "$(python3 -c 'import json,sys; print(json.dumps({"properties": {"failoverDirection": "PrimaryToRecovery",
    "networkType": "VmNetworkAsInput", "networkId": sys.argv[1],
    "providerSpecificDetails": {"instanceType": "InMageRcm", "networkId": sys.argv[1]}}}))' "$vnet")"
  wait_until "the test migration" 120 60 allowed TestFailoverCleanup; fi
  handoff/azure-replicate.sh "$(opt migrate-rg)" "$(vault_name)" "$(opt credential)" --attach-nsg
  note "Test servers are running ('<name>-test'). Check size, subnet, security group and boot now."
  confirm "Clean up the test servers?"
  each testFailoverCleanup '{"properties":{"comments":"iactranslate playbook: test checked"}}'
  wait_until "the test clean-up" 60 30 allowed UnplannedFailover
}

phase_cutover() {
  # Safe to run again: each step is skipped once Azure no longer offers it.
  if allowed UnplannedFailover; then
    launch_check
    # Azure skips "Shut down the virtual machine" for physical sources and leaves them running (KI-144).
    confirm "Cutover copies each server a last time and starts it in Azure. Stop the source servers' apps first: Azure doesn't shut physical servers down (KI-144)."
    each unplannedFailover '{"properties":{"failoverDirection":"PrimaryToRecovery","sourceSiteOperations":"Required","providerSpecificDetails":{"instanceType":"InMageRcm","performShutdown":"true"}}}'
  fi
  if ! allowed CompleteMigration; then
    wait_until "the cutover" 120 60 allowed Commit
    each failoverCommit '{}'
    wait_until "the commit" 30 30 allowed CompleteMigration
  fi
  handoff/azure-replicate.sh "$(opt migrate-rg)" "$(vault_name)" "$(opt credential)" --attach-nsg
  note "Servers are in their planned security groups, and load-balanced ones in their pools (KI-133)."
}

phase_finalize() {
  confirm "Stop replication? The Azure servers stay; the copies from the source stop."
  each remove '{"properties":{"disableProtectionReason":"MigrationComplete"}}'
  note "Replication removed. Delete the source servers and the appliance when you are sure."
}

phase_cleanup_trial() {
  confirm "TRIAL ONLY: delete everything this project built in Azure, migrated servers included."
  # The migrated servers are outside the state and sit in its subnets, so the destroy fails while
  # they exist. Each is found by the name and group its replication body gave it, nothing wider.
  local b vm x refs
  for b in handoff/azure-replicate/*.json; do
    vm="$(py '"%s/providers/Microsoft.Compute/virtualMachines/%s" % (d["properties"]["providerSpecificDetails"]["targetResourceGroupId"], d["properties"]["providerSpecificDetails"]["targetVmName"])' < "$b")"
    az vm show --ids "$vm" -o none 2>/dev/null || continue
    refs="$(az vm show --ids "$vm" --query "[networkProfile.networkInterfaces[].id, [storageProfile.osDisk.managedDisk.id], storageProfile.dataDisks[].managedDisk.id][]" -o tsv)"
    az vm delete --ids "$vm" --yes -o none
    for x in $refs; do
      case "$x" in */networkInterfaces/*) az network nic delete --ids "$x" -o none ;;
                   *) az disk delete --ids "$x" --yes -o none ;; esac
    done
    note "deleted the migrated server $(basename "$vm"), its interfaces and disks"
  done
  # shellcheck disable=SC2046
  "$TF" destroy -input=false -auto-approve $(cat handoff/exclude.args)
  # Azure won't delete the vault while the appliance's fabric is registered (MOP-AZ-MIGRATE step 10).
  if [ -n "$(opt migrate-rg)" ] && az group show -n "$(opt migrate-rg)" -o none 2>/dev/null; then
    local v f c m; v="$(vault)"
    if arm GET "$v?api-version=2024-04-01" >/dev/null 2>&1; then
      for f in $(arm GET "$v/replicationFabrics?api-version=$SR_API" | py '" ".join(x["name"] for x in d["value"])'); do
        for c in $(arm GET "$v/replicationFabrics/$f/replicationProtectionContainers?api-version=$SR_API" | py '" ".join(x["name"] for x in d["value"])'); do
          for m in $(arm GET "$v/replicationFabrics/$f/replicationProtectionContainers/$c/replicationProtectionContainerMappings?api-version=$SR_API" | py '" ".join(x["name"] for x in d["value"])'); do
            arm DELETE "$v/replicationFabrics/$f/replicationProtectionContainers/$c/replicationProtectionContainerMappings/$m?api-version=$SR_API" >/dev/null
          done
        done
        # Mappings go in the background; removing the fabric before they're gone fails with
        # CannotUnregisterPairedCloudsPresent (seen 11 Dec).
        no_mappings() {
          local c
          for c in $(arm GET "$v/replicationFabrics/$f/replicationProtectionContainers?api-version=$SR_API" | py '" ".join(x["name"] for x in d["value"])'); do
            [ "$(arm GET "$v/replicationFabrics/$f/replicationProtectionContainers/$c/replicationProtectionContainerMappings?api-version=$SR_API" | py 'len(d["value"])')" = 0 ] || return 1
          done
        }
        wait_until "the container mappings to be deleted" 20 15 no_mappings
        arm POST "$v/replicationFabrics/$f/remove?api-version=$SR_API" >/dev/null
        note "unregistering the appliance's fabric $f"
      done
      no_fabric() { [ "$(arm GET "$v/replicationFabrics?api-version=$SR_API" | py 'len(d["value"])')" = 0 ]; }
      wait_until "the appliance's fabric to be removed" 20 15 no_fabric
    fi
    az group delete -n "$(opt migrate-rg)" --yes -o none
    note "deleted group $(opt migrate-rg)"
  fi
  note "Left for you: the appliance's app registrations in Entra ID ('<project>…authaadapp', KI-145), the appliance and the source servers."
}

main "$@"

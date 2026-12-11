# Case study: a Linux and a Windows web server moved from Google Cloud to Azure

**11 December 2026. One run of the iactranslate playbook, on real cloud accounts.**

## The job

Two web servers behind one load balancer, one of each operating system:

| Server | Source (Google Cloud) | Target (Azure, westus2) |
|---|---|---|
| azpb-web-01 | RHEL 9.7, httpd, e2-small, 20 GB | Standard_D2as_v5 |
| azpb-web-02 | Windows Server 2022, IIS, e2-medium, 50 GB | Standard_D2as_v5 |

Input: a two-line inventory CSV. Output: both servers serving from an Azure load balancer, with the
source servers and the migration tooling cleaned up afterwards.

## How it ran

1. **Translate** the inventory into Azure infrastructure code: virtual network, subnets, security
   group, load balancer and VM sizes.
2. **Generate the playbook**: one resumable script, phase by phase.
3. **Build the landing zone** (15 resources) and the Azure Migrate project, vault, replication
   cache and appliance registration key, all from the command line.
4. **Replicate** both servers through Azure Migrate's agent-based path, each with the credential
   for its operating system.
5. **Test** in Azure, checked inside each test VM: web service up, hostname kept, planned size,
   subnet and security group. Test VMs then removed.
6. **Cut over**: final sync, start in Azure, commit, then place each server in its security group
   and the load balancer's backend pool.
7. **Finalize** replication, then **clean up** both clouds.

## Results

| Check | Result |
|---|---|
| Load balancer, 20 requests | 10 answered by the Linux server, 10 by the Windows server |
| Test migration | Both booted; httpd `active`, IIS `Running`, each serving its own page |
| Network placement | Both in the planned security group and load-balancer pool |
| Replication to protected | About 80 minutes from request |
| Cutover to serving | 13 minutes |
| Operator's manual steps | Signing in the Azure Migrate appliance and adding two credentials |
| Cleanup | Both clouds back to their starting state |

## Screenshots

Rendered from live command output captured during the run.

**Source servers on Google Cloud**

![Source servers](images/1-google-sources.png)

**The same servers running in Azure**

![Azure VMs](images/2-azure-vms.png)

**The Azure load balancer answering from both servers**

![Load balancer](images/3-load-balancer.png)

**Security group and pool per server**

![Pool and security group](images/4-pool-nsg.png)

**Test migration, checked inside each Azure test VM**

![Test migration](images/6-test-migration.png)

**Run timeline**

![Timeline](images/5-timeline.png)

Author: Sai Kolanupaka

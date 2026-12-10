# terraform-azure-fortidspm

Terraform module that deploys one FortiDSPM **scan engine** into a single Azure
location: a resource group, its networking, a managed identity with the roles
the scanner needs, and the VM appliance.

This module belongs to the **FortiDSPM** architecture, in which the scan engine
pushes results to FortiCNAPP through presigned URLs. It is not related to
[`terraform-azure-dspm`](https://github.com/lacework/terraform-azure-dspm),
which implements the earlier design where results landed in the customer's own
storage account and FortiCNAPP read them back.

## What it creates

| Resource | Purpose |
|---|---|
| `lacework_integration_azure_fortidspm` (global instance only) | Registers the tenant with FortiCNAPP; FortiDSPM issues the per-location activation tokens and image URLs |
| `azurerm_storage_account`, `azurerm_storage_container`, `azurerm_storage_blob`, `azurerm_image` | Server-side copy of the scan engine image VHD into this subscription and the managed image the VM boots from |
| `azurerm_resource_group`, `azurerm_virtual_network`, `azurerm_subnet` | Isolated network |
| `azurerm_nat_gateway` + `azurerm_public_ip` | Outbound-only egress with a fixed source IP (module-created subnet only; its default outbound access is off) |
| `azurerm_subnet` service endpoint `Microsoft.Storage` | Storage traffic stays on the Azure backbone, off the NAT gateway. The engine scans only storage accounts in its own location; one restricted to selected networks needs a virtual network rule for the scan engine subnet (`subnet_id` output), not an IP rule for the NAT IP. A `subnet_id` subnet needs its owner to enable this service endpoint first |
| `azurerm_network_security_group` | Egress TCP 443, UDP 123 and the Azure platform endpoints (DNS and VM agent on 168.63.129.16, IMDS on 169.254.169.254), everything else denied; nothing is allowed in. On the NIC, so it also applies in a `subnet_id` subnet, where DNS to the VNet's custom DNS servers keeps working |
| `azurerm_user_assigned_identity` + role assignments | Read access the scanner needs |
| `azuread_app_role_assignment` (`graph_roles.tf`) | Microsoft Graph app roles for the identity |
| Tenant-wide grants (`tenant_grants.tf`) | Optional, for tenant-level deployments |
| `azurerm_virtual_machine` | The scan engine appliance itself |

## Usage

One module instance per location. Exactly one instance sets `global = true`:
it creates the `lacework_integration_azure_fortidspm` resource, which
registers the tenant and subscription with FortiCNAPP and receives from
FortiDSPM one single-use activation token and one signed URL to the scan
engine image VHD per location. Every instance copies its own location's VHD
into a storage account in this subscription (server-side, no bytes through the
machine running terraform), builds a managed image from it and boots the VM
from that image. The non-global instances take the global one as
`global_module_reference`. One `terraform apply` covers every location.

```hcl
terraform {
  required_providers {
    azurerm  = { source = "hashicorp/azurerm", version = ">= 3.107, < 4.0" }
    azuread  = { source = "hashicorp/azuread", version = ">= 2.47, < 4.0" }
    azapi    = { source = "Azure/azapi", version = ">= 2.0, < 3.0" }
    lacework = { source = "lacework/lacework", version = "~> 2.0" }
  }
}

provider "azurerm" {
  features {}
  subscription_id = "11111111-1111-1111-1111-111111111111" # ARM_* credentials from the environment
}

provider "azuread" {}
provider "lacework" {} # LW_ACCOUNT / LW_API_KEY / LW_API_SECRET from the environment

module "lacework_azure_fortidspm_westus2" {
  source  = "lacework/fortidspm/azure"
  version = "~> 0.5.5"

  global                    = true
  lacework_integration_name = "azure-dspm-production"
  tenant_id                 = "00000000-0000-0000-0000-000000000000"
  subscription_id           = "11111111-1111-1111-1111-111111111111"
  regions                   = ["westus2", "eastus"]
  location                  = "westus2"
}

module "lacework_azure_fortidspm_eastus" {
  source  = "lacework/fortidspm/azure"
  version = "~> 0.5.5"

  global_module_reference = module.lacework_azure_fortidspm_westus2
  location                = "eastus"
}
```

The activation token is single-use. Rebuilding a VM needs a new token, which
means a new integration: taint the module's
`lacework_integration_azure_fortidspm` resource and apply again. The image URL
is signed for a limited time and is re-signed on every FortiDSPM call, so the
copied blob ignores later changes to it.

## Inputs

| Name | Description |
|---|---|
| `location` | Azure location this instance deploys into, as a code (`centralus`) or display name (`"Central US"`). |
| `global` | Create the FortiCNAPP DSPM integration in this instance. Exactly one instance per deployment. Default `false`. |
| `global_module_reference` | The instance with `global = true`, passed whole (`module.<name>`). Required when `global = false`. |
| `regions` | Every location a scan engine is deployed in, including this one, as codes or display names, each location once. FortiDSPM receives the codes. Global instance only. |
| `lacework_integration_name` | Name of the FortiCNAPP DSPM integration. Global instance only. Default `azure-fortidspm`. |
| `tenant_id` | Azure tenant the scan engines belong to. Empty = tenant of the current credentials. Global instance only. |
| `subscription_id` | Subscription the scan engines are deployed in. Empty = subscription of the current credentials. Global instance only. |

Optional, with defaults: `report_deployment_status` (tell FortiDSPM the
location's scan engine is up, default `true`), `subnet_id`, `vnet_address_space`,
`subnet_address_prefixes`, `office_ip`, `enable_public_ip`, `vm_size`, `zone`,
`data_disk_size_gb`, `admin_username`, `admin_password`, `tenant_level`,
`enable_monitor_audit_logs`, `rbac_scope_id`, `user_assigned_identity_id`,
`extra_tags`, `monitored_storage_account_ids`, `log_analytics_retention_days`,
`enable_graph_permissions`, `image_storage_account_tier`.

## Outputs

Per instance: `vm_id`, `resource_group_name`, `private_ip`, `public_ip`,
`nat_gateway_public_ip`, `subnet_id`, `identity_principal_id`, `identity_client_id`, `identity_id`, `nsg_id`,
`image_id` (the managed image built here), `log_analytics_workspace_id`.

Shared, read by the non-global instances through `global_module_reference`:
`lacework_integration_guid`, `deployment_id`, `deployment_name`, `env_id`,
`activation_tokens` (sensitive), `image_urls` (sensitive), `hyperv_generations`.

## Notes

**Naming is deterministic — there is no random suffix.** Names combine the
location (so every resource shows its region) with `deployment_id` (which keeps
separate deployments apart). Re-deploying the same `deployment_id` into the same
subscription therefore fails on the duplicate resource group, which is a
deliberate guard against deploying the same profile twice.

**The VM size is picked at plan time.** With `vm_size` empty, the module takes
the first of `Standard_D8s_v5`, `Standard_D8s_v4`, `Standard_D8s_v3`,
`Standard_D8as_v5` that the subscription may use in the location (and in `zone`,
when set), read from the Microsoft.Compute SKUs API through `azapi`. Azure
restricts sizes per subscription, so the same location can work for one
subscription and not another. A location where none is usable fails the plan
before anything is created; the subscription owner can request access to the
size through an Azure support request.

Among the usable sizes, the first one with 8 vCPUs of quota left in its family
and in the regional total wins (Microsoft.Compute usages API). Subscriptions
often have no quota for the newest families, so this is commonly
`Standard_D8s_v4` or `Standard_D8s_v3` rather than `Standard_D8s_v5`. Quota only
orders the choice: when no usable size has quota left, the first usable one is
used and Azure rejects it at apply with the quota to raise. The VM ignores later
changes to `vm_size`, so a re-plan or a module upgrade never resizes a running
scan engine; to change its size, taint or replace the VM.

**`activation_token` is single-use.** The appliance exchanges it for long-lived
credentials the first time it boots. If the VM is ever rebuilt, ask FortiDSPM
for a fresh token — reusing the spent one leaves the appliance unregistered.

**A rotated token does not replace the VM on its own.** `os_profile` carries
both the password and the token, and the Azure API returns neither, so the
resource ignores changes to it to keep plans clean. When a fresh token has to be
seeded, taint the VM:

```
terraform taint 'module.lacework_azure_fortidspm_westus2.azurerm_virtual_machine.main'
```

**`admin_password` exists only because Azure demands one.** The appliance takes
no inbound traffic in the default configuration — no public IP, and no inbound
NSG rule unless `office_ip` is set — and operators reach it through the serial
console. It has a working default; override it if a deployment needs its own.

**Upgrading from an earlier version.** A deployment made with an earlier
version (tested from v0.5.2) is upgraded in place; the scan engine VM is not
replaced and keeps scanning. This version routes the scan engine's outbound
traffic through a NAT gateway with a fixed public IP, reaches storage over a
`Microsoft.Storage` service endpoint and restricts the network security group.

1. Change `source` to `lacework/fortidspm/azure` and set `version` (or change
   `?ref=` to the new tag), then run `terraform init -upgrade`. This version
   needs azurerm `>= 3.107`; plain `terraform init` fails when the lock file
   holds an older azurerm.
2. Run `terraform plan`. Expected per location: NAT gateway, its public IP and
   two associations **added**; subnet (storage service endpoint), network
   security group and `lacework_fortidspm_deployment_status` **updated
   in-place**; nothing destroyed, VM and disks untouched. A deployment in a
   `subnet_id` subnet gets no NAT gateway and no service endpoint; only its
   network security group changes.
3. Run `terraform apply`. The engine reconnects through the NAT gateway within
   a minute, without a restart. `nat_gateway_public_ip` shows the new outbound
   IP, so update any firewall or allowlist (other than storage) that allowed
   the old one. Storage accounts see the scan engine subnet instead (service
   endpoint): for one restricted to selected networks, add a virtual network
   rule for the `subnet_id` output.
4. Optional. The subnet keeps Azure's default outbound access, which a new
   deployment turns off, so if the NAT gateway were ever removed the engine
   would fall back to an Azure-assigned IP instead of losing connectivity. To
   make the deployment identical to a new one, disable it and deallocate/start
   the VM; the change only reaches a VM that has been deallocated. The engine
   is offline for about 5 to 7 minutes and an interrupted scan resumes after
   it reconnects. Repeat for each location; Terraform ignores this setting, so
   `terraform plan` stays clean afterwards.

```
RG=rg-westus2-mydeployment-a1b2c3d4   # from the resource_group_name output
N=${RG#rg-}
az network vnet subnet update -g "$RG" --vnet-name "vnet-$N" -n "snet-$N" --default-outbound false
az vm deallocate -g "$RG" -n "vm-$N" && az vm start -g "$RG" -n "vm-$N"
```

## License

MIT. See [LICENSE](./LICENSE).

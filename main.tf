# Declares which providers this module uses, without constraining their
# versions. Terraform warns "Reference to undefined provider" when a root passes
# `providers = { azurerm = azurerm.<alias> }` to a module that never named
# azurerm, and then guesses hashicorp/azurerm — correctly, but on a guess.
#
# No versions here on purpose: the generated root module carries those, so there
# is one place to change them. Terraform intersects the constraints of every
# module, and a block with sources only adds nothing to intersect.
#
# azuread is listed because graph_roles.tf grants the scan engine's managed
# identity Microsoft Graph app roles.
locals {
  # location and regions accept the Azure display name ("Central US") or the code
  # (centralus). FortiDSPM, the activation token / image URL keys and resource names
  # all use the code.
  location = lower(replace(var.location, " ", ""))
  regions  = [for r in var.regions : lower(replace(r, " ", ""))]

  integration = var.global ? {
    lacework_integration_guid = lacework_integration_azure_fortidspm.main[0].intg_guid
    deployment_id             = lacework_integration_azure_fortidspm.main[0].deployment_id
    deployment_name           = lacework_integration_azure_fortidspm.main[0].deployment_name
    env_id                    = lacework_integration_azure_fortidspm.main[0].env_id
    activation_tokens         = lacework_integration_azure_fortidspm.main[0].activation_tokens
    image_urls                = lacework_integration_azure_fortidspm.main[0].image_urls
    hyperv_generations        = lacework_integration_azure_fortidspm.main[0].hyperv_generations
  } : var.global_module_reference

  activation_token  = lookup(local.integration.activation_tokens, local.location, "")
  image_url         = lookup(local.integration.image_urls, local.location, "")
  hyperv_generation = lookup(local.integration.hyperv_generations, local.location, "V1")

  dep_name_clean = trim(replace(lower(local.integration.deployment_name), "/[^a-z0-9]+/", "-"), "-")
  dep_name_short = trim(substr(local.dep_name_clean, 0, 15), "-")
  dep_id_short   = substr(local.integration.deployment_id, 0, 8)
  name           = "${local.location}-${local.dep_name_short}-${local.dep_id_short}"

  # Storage account names are 3-24 lowercase alphanumerics and globally unique.
  image_storage_account = "fdspm${substr(md5("${data.azurerm_subscription.current.subscription_id}-${local.name}"), 0, 18)}"

  common_tags = merge({
    "fortidspm:role"            = "scan_engine"
    "fortidspm:managed"         = "terraform"
    "fortidspm:deployment_name" = local.integration.deployment_name
    "fortidspm:deployment_id"   = local.integration.deployment_id
  }, local.integration.env_id != "" ? { "fortidspm:env_id" = local.integration.env_id } : {}, var.extra_tags)

  create_subnet = var.subnet_id == ""
  subnet_id     = local.create_subnet ? azurerm_subnet.main[0].id : var.subnet_id

  # Tenant root management group id (its name == the tenant id). Used by the
  # DINE policy in tenant_grants.tf when tenant_level = true.
  tenant_mg_id = "/providers/Microsoft.Management/managementGroups/${data.azurerm_client_config.current.tenant_id}"

  # Scope for the DIRECT role assignments below -- deliberately NEVER the
  # management group. Two of the three roles carry DataActions (Storage Blob
  # Data Contributor, Log Analytics Reader) and at MG scope the data plane is
  # not updated for hours (AuthorizationPermissionMismatch); custom DataActions
  # roles can't be assigned at MG at all. So the direct grant always lands on a
  # subscription, giving the VM data-plane access at first boot (see
  # azurerm_virtual_machine.main depends_on):
  #   - tenant_level = true  -> the DEPLOYMENT subscription. The OTHER tenant
  #     subscriptions are granted asynchronously by the DINE policy in
  #     tenant_grants.tf (which excludes this deployment subscription).
  #   - tenant_level = false -> rbac_scope_id if set, else this subscription.
  rbac_scope = var.tenant_level ? data.azurerm_subscription.current.id : (var.rbac_scope_id != "" ? var.rbac_scope_id : data.azurerm_subscription.current.id)

  # Managed identity: ALWAYS user-assigned. By default the module creates one
  # (azurerm_user_assigned_identity.main below); user_assigned_identity_id
  # overrides with a pre-created identity (e.g. one a customer admin already
  # granted Microsoft Graph permissions to — see graph_roles.tf / runbook).
  # Because the identity exists before the VM, every grant (ARM RBAC + Graph)
  # completes before first boot — the system-assigned principal used to appear
  # only after VM build, racing RBAC propagation against the appliance's first
  # test_connection/fetch_storage (AuthorizationFailed).
  use_provided_mi   = var.user_assigned_identity_id != ""
  ua_id_parts       = local.use_provided_mi ? split("/", var.user_assigned_identity_id) : []
  ua_name           = local.use_provided_mi ? element(local.ua_id_parts, length(local.ua_id_parts) - 1) : ""
  ua_resource_group = local.use_provided_mi ? local.ua_id_parts[4] : ""

  # Provided path reads the ID back from the data source, not the raw var:
  # the data source normalizes segment casing (e.g. az CLI emits lowercase
  # "resourcegroups", which azurerm_virtual_machine's identity_ids rejects).
  mi_id           = local.use_provided_mi ? one(data.azurerm_user_assigned_identity.provided[*].id) : one(azurerm_user_assigned_identity.main[*].id)
  mi_principal_id = local.use_provided_mi ? one(data.azurerm_user_assigned_identity.provided[*].principal_id) : one(azurerm_user_assigned_identity.main[*].principal_id)
  mi_client_id    = local.use_provided_mi ? one(data.azurerm_user_assigned_identity.provided[*].client_id) : one(azurerm_user_assigned_identity.main[*].client_id)
}

data "azurerm_subscription" "current" {}
data "azurerm_client_config" "current" {}

# The VM sizes this subscription may use in var.location (and var.zone, when
# pinned). Azure restricts sizes per subscription: some get no D-series at all
# in northeurope while others do. Read at plan time, so a location with no
# usable size fails before anything is created.
data "azapi_resource_list" "vm_skus" {
  type      = "Microsoft.Compute/skus@2021-07-01"
  parent_id = data.azurerm_subscription.current.id
  query_parameters = {
    "$filter" = ["location eq '${local.location}'"]
  }
  # length(...) == `0`, not !(...): azapi's JMESPath does not treat an empty
  # array as false, so the negation would drop every size.
  response_export_values = {
    usable = format("value[?resourceType == 'virtualMachines' && length(restrictions[?type == 'Location']) == `0`%s].name",
      var.zone != "" ? " && length(restrictions[?type == 'Zone' && contains(restrictionInfo.zones, '${var.zone}')]) == `0`" : ""
    )
    # Quota family and vCPU count of the candidates, for vm_usages below.
    candidates = "value[?resourceType == 'virtualMachines' && contains(`${jsonencode(local.vm_size_candidates)}`, name)].{name: name, family: family, vcpus: capabilities[?name == 'vCPUs'].value | [0]}"
  }

  lifecycle {
    postcondition {
      condition     = anytrue([for s in local.vm_size_candidates : contains(self.output.usable, s)])
      error_message = "No scan engine VM size is available in ${local.location}: ${join(", ", local.vm_size_candidates)} are not offered or are restricted for subscription ${data.azurerm_subscription.current.subscription_id}. Request access to them through an Azure support request, or deselect this region."
    }
  }
}

# vCPU quota per family, and the regional total ("cores"), in var.location. A
# size that is not restricted can still have no quota left: subscriptions often
# get 0 for the newest families, and Azure only says so when the VM is created.
data "azapi_resource_list" "vm_usages" {
  type      = "Microsoft.Compute/locations/usages@2023-07-01"
  parent_id = "${data.azurerm_subscription.current.id}/providers/Microsoft.Compute/locations/${local.location}"
  response_export_values = {
    usages = "value[].{name: name.value, current: currentValue, limit: limit}"
  }
}

locals {
  # Every candidate is 8 vCPU / 32 GiB and boots a Gen1 image, in the order
  # they are tried; the image defaults to V1 (local.hyperv_generation), so no v6.
  vm_size_candidates = var.vm_size != "" ? [var.vm_size] : ["Standard_D8s_v5", "Standard_D8s_v4", "Standard_D8s_v3", "Standard_D8as_v5"]
  usable_vm_sizes    = [for s in local.vm_size_candidates : s if contains(data.azapi_resource_list.vm_skus.output.usable, s)]

  vcpu_quota_left = { for u in data.azapi_resource_list.vm_usages.output.usages : u.name => u.limit - u.current... }
  candidate_skus  = { for s in data.azapi_resource_list.vm_skus.output.candidates : s.name => s }
  # Usable sizes with enough vCPU quota left in their family and in the regional
  # total. A family or vCPU count the APIs do not report is not held against.
  vm_sizes_with_quota = [
    for s in local.usable_vm_sizes : s
    if alltrue([
      for q in [try(local.candidate_skus[s].family, ""), "cores"] :
      try(min(local.vcpu_quota_left[q]...), 1e9) >= try(tonumber(local.candidate_skus[s].vcpus), 0)
    ])
  ]
  # Quota only orders the choice, it never fails the plan: this module cannot
  # tell at plan time whether its own VM already exists (the name comes from the
  # FortiDSPM integration), and that VM's vCPUs count as used. When no usable
  # size has quota left, the first usable one goes to Azure, which rejects it
  # with the quota to raise. The VM ignores later vm_size changes, so a re-plan
  # never resizes it.
  vm_size = concat(local.vm_sizes_with_quota, local.usable_vm_sizes)[0]
}

# Read the pre-created user-assigned MI (only when one is provided) to get its
# principal_id for the role assignments. Assumed to be in the deployment subscription.
data "azurerm_user_assigned_identity" "provided" {
  count               = var.user_assigned_identity_id != "" ? 1 : 0
  name                = local.ua_name
  resource_group_name = local.ua_resource_group
}

# ---------------------------------------------------------------------------
# Resource group for everything this module creates.
# ---------------------------------------------------------------------------
resource "lacework_integration_azure_fortidspm" "main" {
  count = var.global ? 1 : 0

  name            = var.lacework_integration_name
  tenant_id       = var.tenant_id != "" ? var.tenant_id : data.azurerm_client_config.current.tenant_id
  subscription_id = var.subscription_id != "" ? var.subscription_id : data.azurerm_subscription.current.subscription_id
  regions         = local.regions
  tenant_level    = var.tenant_level

  lifecycle {
    precondition {
      condition     = length(local.regions) > 0
      error_message = "regions must list every location a scan engine is deployed in when global = true."
    }
  }
}

resource "azurerm_resource_group" "main" {
  name     = "rg-${local.name}"
  location = local.location
  tags     = local.common_tags
}

# User-assigned managed identity for the VM, created per region unless a
# pre-created one is provided via user_assigned_identity_id. Created before
# the VM so all role assignments complete before first boot (see locals).
# The scan engine image arrives as a signed URL to a VHD page blob in
# Fortinet's storage. Azure copies it server-side into this subscription; no
# bytes pass through the machine running terraform. A managed image built from
# the copy is what the VM boots from, so the image never has to be shared
# across tenants. The URL is re-signed on every FortiDSPM call, so it is
# ignored after the first copy.
resource "azurerm_storage_account" "image" {
  name                     = local.image_storage_account
  resource_group_name      = azurerm_resource_group.main.name
  location                 = azurerm_resource_group.main.location
  account_tier             = var.image_storage_account_tier
  account_replication_type = "LRS"
  account_kind             = "StorageV2"
  tags                     = local.common_tags
}

resource "azurerm_storage_container" "image" {
  name                  = "scan-engine-image"
  storage_account_name  = azurerm_storage_account.image.name
  container_access_type = "private"
}

resource "azurerm_storage_blob" "image" {
  name                   = "fortidspm-scan-engine.vhd"
  storage_account_name   = azurerm_storage_account.image.name
  storage_container_name = azurerm_storage_container.image.name
  type                   = "Page"
  source_uri             = local.image_url

  lifecycle {
    ignore_changes = [source_uri]
    precondition {
      condition     = local.image_url != ""
      error_message = "FortiDSPM issued no image URL for location ${local.location}; add it to the global instance's regions."
    }
  }
}

resource "azurerm_image" "scan_engine" {
  name                = "img-${local.name}"
  resource_group_name = azurerm_resource_group.main.name
  location            = azurerm_resource_group.main.location
  hyper_v_generation  = local.hyperv_generation
  tags                = local.common_tags

  os_disk {
    os_type  = "Linux"
    os_state = "Generalized"
    blob_uri = azurerm_storage_blob.image.url
    caching  = "ReadWrite"
  }
}

resource "azurerm_user_assigned_identity" "main" {
  count               = var.user_assigned_identity_id == "" ? 1 : 0
  name                = "id-${local.name}"
  resource_group_name = azurerm_resource_group.main.name
  location            = azurerm_resource_group.main.location
  tags                = local.common_tags
}

# ---------------------------------------------------------------------------
# Networking (VNet/subnet only created when subnet_id is empty).
# ---------------------------------------------------------------------------
resource "azurerm_virtual_network" "main" {
  count               = local.create_subnet ? 1 : 0
  name                = "vnet-${local.name}"
  resource_group_name = azurerm_resource_group.main.name
  location            = azurerm_resource_group.main.location
  address_space       = var.vnet_address_space
  tags                = local.common_tags
}

resource "azurerm_subnet" "main" {
  count                = local.create_subnet ? 1 : 0
  name                 = "snet-${local.name}"
  resource_group_name  = azurerm_resource_group.main.name
  virtual_network_name = azurerm_virtual_network.main[0].name
  address_prefixes     = var.subnet_address_prefixes

  # Storage traffic stays on the Azure backbone; all other egress goes through
  # the NAT gateway below, never Azure's implicit default outbound access.
  service_endpoints               = ["Microsoft.Storage"]
  default_outbound_access_enabled = false

  # Changing default outbound access forces a new subnet, which Azure refuses
  # while the scan engine NIC is attached. A subnet created with it enabled
  # keeps it; the NAT gateway association still carries its egress.
  lifecycle {
    ignore_changes = [default_outbound_access_enabled]
  }
}

# ---------------------------------------------------------------------------
# NAT gateway: the fixed source IP of scan_engine outbound traffic (storage
# goes through the service endpoint instead).
# Only for the module-created subnet; a customer subnet keeps its own egress.
# ---------------------------------------------------------------------------
resource "azurerm_public_ip" "nat" {
  count               = local.create_subnet ? 1 : 0
  name                = "pip-ng-${local.name}"
  resource_group_name = azurerm_resource_group.main.name
  location            = azurerm_resource_group.main.location
  allocation_method   = "Static"
  sku                 = "Standard"
  zones               = var.zone != "" ? [var.zone] : null
  tags                = local.common_tags
}

resource "azurerm_nat_gateway" "main" {
  count               = local.create_subnet ? 1 : 0
  name                = "ng-${local.name}"
  resource_group_name = azurerm_resource_group.main.name
  location            = azurerm_resource_group.main.location
  sku_name            = "Standard"
  zones               = var.zone != "" ? [var.zone] : null
  tags                = local.common_tags
}

resource "azurerm_nat_gateway_public_ip_association" "main" {
  count                = local.create_subnet ? 1 : 0
  nat_gateway_id       = azurerm_nat_gateway.main[0].id
  public_ip_address_id = azurerm_public_ip.nat[0].id
}

resource "azurerm_subnet_nat_gateway_association" "main" {
  count          = local.create_subnet ? 1 : 0
  subnet_id      = azurerm_subnet.main[0].id
  nat_gateway_id = azurerm_nat_gateway.main[0].id
}

# ---------------------------------------------------------------------------
# NSG: outbound TCP 443 and UDP 123 plus the Azure platform endpoints, inbound
# only the office IP (debug). Associated to the NIC so an externally-provided
# subnet is never mutated, and the rules also apply there. scan_engine
# initiates HTTPS/WSS to Fortinet's control plane and to customer storage; it
# accepts no inbound connections in normal operation.
# ---------------------------------------------------------------------------
resource "azurerm_network_security_group" "main" {
  name                = "nsg-${local.name}"
  resource_group_name = azurerm_resource_group.main.name
  location            = azurerm_resource_group.main.location
  tags                = local.common_tags

  dynamic "security_rule" {
    for_each = var.office_ip != "" ? [1] : []
    content {
      name                       = "allow-ssh-https-from-office"
      priority                   = 100
      direction                  = "Inbound"
      access                     = "Allow"
      protocol                   = "Tcp"
      source_port_range          = "*"
      destination_port_ranges    = ["22", "443"]
      source_address_prefix      = var.office_ip
      destination_address_prefix = "*"
    }
  }

  # Outbound: HTTPS/WSS (control plane, storage, Microsoft Graph, Entra ID)
  # and NTP to anywhere; the Azure platform endpoints the VM needs (DNS and
  # the VM agent on 168.63.129.16, IMDS and managed identity tokens on
  # 169.254.169.254); everything else is denied.
  security_rule {
    name                       = "allow-https-outbound"
    priority                   = 100
    direction                  = "Outbound"
    access                     = "Allow"
    protocol                   = "Tcp"
    source_port_range          = "*"
    destination_port_range     = "443"
    source_address_prefix      = "*"
    destination_address_prefix = "*"
  }

  security_rule {
    name                       = "allow-ntp-outbound"
    priority                   = 110
    direction                  = "Outbound"
    access                     = "Allow"
    protocol                   = "Udp"
    source_port_range          = "*"
    destination_port_range     = "123"
    source_address_prefix      = "*"
    destination_address_prefix = "*"
  }

  security_rule {
    name                       = "allow-azure-dns-outbound"
    priority                   = 120
    direction                  = "Outbound"
    access                     = "Allow"
    protocol                   = "*"
    source_port_range          = "*"
    destination_port_range     = "53"
    source_address_prefix      = "*"
    destination_address_prefix = "168.63.129.16"
  }

  security_rule {
    name                       = "allow-azure-vm-agent-outbound"
    priority                   = 130
    direction                  = "Outbound"
    access                     = "Allow"
    protocol                   = "Tcp"
    source_port_range          = "*"
    destination_port_ranges    = ["80", "32526"]
    source_address_prefix      = "*"
    destination_address_prefix = "168.63.129.16"
  }

  security_rule {
    name                       = "allow-imds-outbound"
    priority                   = 140
    direction                  = "Outbound"
    access                     = "Allow"
    protocol                   = "Tcp"
    source_port_range          = "*"
    destination_port_range     = "80"
    source_address_prefix      = "*"
    destination_address_prefix = "169.254.169.254"
  }

  security_rule {
    name                       = "deny-all-outbound"
    priority                   = 4096
    direction                  = "Outbound"
    access                     = "Deny"
    protocol                   = "*"
    source_port_range          = "*"
    destination_port_range     = "*"
    source_address_prefix      = "*"
    destination_address_prefix = "*"
  }
}

resource "azurerm_public_ip" "main" {
  count               = var.enable_public_ip ? 1 : 0
  name                = "pip-${local.name}"
  resource_group_name = azurerm_resource_group.main.name
  location            = azurerm_resource_group.main.location
  allocation_method   = "Static"
  sku                 = "Standard"
  zones               = var.zone != "" ? [var.zone] : null
  tags                = local.common_tags
}

resource "azurerm_network_interface" "main" {
  name                = "nic-${local.name}"
  resource_group_name = azurerm_resource_group.main.name
  location            = azurerm_resource_group.main.location
  tags                = local.common_tags

  ip_configuration {
    name                          = "ipconfig1"
    subnet_id                     = local.subnet_id
    private_ip_address_allocation = "Dynamic"
    public_ip_address_id          = var.enable_public_ip ? azurerm_public_ip.main[0].id : null
  }
}

resource "azurerm_network_interface_security_group_association" "main" {
  network_interface_id      = azurerm_network_interface.main.id
  network_security_group_id = azurerm_network_security_group.main.id
}

resource "azurerm_managed_disk" "data" {
  name                 = "disk-${local.name}-data"
  resource_group_name  = azurerm_resource_group.main.name
  location             = azurerm_resource_group.main.location
  storage_account_type = "StandardSSD_LRS"
  create_option        = "Empty"
  disk_size_gb         = var.data_disk_size_gb
  zone                 = var.zone != "" ? var.zone : null
  tags                 = local.common_tags
}

# ---------------------------------------------------------------------------
# VM running the scan_engine appliance.
#
# Uses the legacy azurerm_virtual_machine (NOT azurerm_linux_virtual_machine)
# on purpose: legacy supports the inline storage_data_disk block, so the data
# disk is attached in the same ARM call and is present at the appliance's FIRST
# boot. With the modern resource the data disk can only be attached via a
# separate azurerm_virtual_machine_data_disk_attachment, which races first boot
# and makes fdtinit.sh fall into the in-memory path. (Verified.)
#
# activation_token is delivered via os_profile.custom_data. The legacy resource
# base64-encodes custom_data internally, so we pass the RAW JWT here (NOT
# base64encode()). Azure delivers it as customData; waagent
# (Provisioning.DecodeCustomData=n) writes the still-base64 value to
# /var/lib/waagent/CustomData; azure_init.py base64-decodes it back to the JWT.
# ---------------------------------------------------------------------------
resource "azurerm_virtual_machine" "main" {
  # All grants (ARM RBAC + Graph app roles) must exist before the VM is
  # created: the appliance calls test_connection/fetch_storage at first boot
  # and previously hit AuthorizationFailed racing RBAC propagation. VM build
  # time (~minutes) absorbs the remaining propagation delay. The graph entry
  # is a no-op when enable_graph_permissions = false (empty for_each); when
  # enabled, an applier without directory privilege now fails BEFORE the VM
  # is built (activation token not consumed) instead of after.
  depends_on = [
    azurerm_role_assignment.reader,
    azurerm_role_assignment.blob_contributor,
    azurerm_role_assignment.log_analytics_reader,
    azuread_app_role_assignment.graph,
    # The module-created subnet has no default outbound access, so the NAT
    # gateway must be attached (with its IP) before the appliance first boots
    # and activates.
    azurerm_subnet_nat_gateway_association.main,
    azurerm_nat_gateway_public_ip_association.main,
  ]

  name                             = "vm-${local.name}"
  resource_group_name              = azurerm_resource_group.main.name
  location                         = azurerm_resource_group.main.location
  vm_size                          = local.vm_size
  zones                            = var.zone != "" ? [var.zone] : null
  network_interface_ids            = [azurerm_network_interface.main.id]
  delete_os_disk_on_termination    = true
  delete_data_disks_on_termination = false

  storage_image_reference {
    id = azurerm_image.scan_engine.id
  }

  storage_os_disk {
    name              = "osdisk-${local.name}"
    caching           = "None"
    create_option     = "FromImage"
    managed_disk_type = "StandardSSD_LRS"
  }

  # Inline data disk -> present at first boot (see header comment).
  storage_data_disk {
    name            = azurerm_managed_disk.data.name
    managed_disk_id = azurerm_managed_disk.data.id
    create_option   = "Attach"
    lun             = 0
    disk_size_gb    = var.data_disk_size_gb
    caching         = "None"
  }

  os_profile {
    computer_name  = "vm-${local.name}"
    admin_username = var.admin_username
    admin_password = var.admin_password
    custom_data    = local.activation_token # raw JWT; provider base64-encodes
  }

  os_profile_linux_config {
    disable_password_authentication = false
  }

  # Exactly ONE identity must be attached: the appliance's connector uses a
  # bare DefaultAzureCredential() (no managed_identity_client_id), and IMDS
  # only auto-resolves the identity when a single one is present.
  identity {
    type         = "UserAssigned"
    identity_ids = [local.mi_id]
  }

  boot_diagnostics {
    enabled     = true
    storage_uri = "" # managed boot-diagnostics storage
  }

  tags = local.common_tags

  # Password / custom_data are not returned by the API; ignore so plans stay
  # clean. NOTE: rotating activation_token therefore won't auto-replace the VM
  # — `terraform taint azurerm_virtual_machine.main` (or temporarily remove
  # this ignore) when a fresh token must be re-seeded.
  # vm_size is picked again on every plan from restrictions and quota, and this
  # VM's own vCPUs count against that quota; ignore it so a re-plan or a module
  # upgrade never resizes a running scan engine.
  lifecycle {
    ignore_changes = [os_profile, vm_size]
    precondition {
      condition     = var.global || var.global_module_reference.lacework_integration_guid != ""
      error_message = "Set global = true on exactly one module instance and pass it as global_module_reference to the others."
    }
    precondition {
      condition     = local.activation_token != ""
      error_message = "FortiDSPM issued no activation token for location ${local.location}; add it to the global instance's regions."
    }
  }
}

# ---------------------------------------------------------------------------
# RBAC for the scan_engine managed identity. Roles map to what the Azure
# connector (dlpcode/storage/connector/azure) actually calls:
#   - Reader: list storage accounts (StorageManagementClient), read the
#     activity log (MonitorManagementClient, Microsoft.Storage +
#     Microsoft.Authorization), read roleAssignments (AuthorizationManagementClient).
#   - Storage Blob Data Contributor: read + copy + quarantine + delete blobs
#     and create containers (azure_file_ops: download/upload/upload_from_url/
#     delete_blob/create_container; azure_recycle undelete). Read-only is NOT
#     enough — remediation writes and deletes.
#   - Log Analytics Reader: query StorageBlobLogs in the blob-audit workspace
#     (azure_activity LogsQueryClient.query_workspace). Plain Reader does not
#     grant the Log Analytics data-query action.
#
# NOT covered here (separate from ARM RBAC): the connector also calls Microsoft
# Graph (azure_container_permission: /users /groups /servicePrincipals) to
# resolve identities. That needs Graph application permissions (User.Read.All,
# Group.Read.All, Application.Read.All) granted to this managed identity via
# azuread_app_role_assignment + admin consent — requires the azuread provider
# and directory-level privilege, so it is handled out of this module.
# ---------------------------------------------------------------------------
# The three grants below target local.rbac_scope, which is always a SUBSCRIPTION
# (never the management group -- see the rbac_scope local for why). When
# tenant_level = true they cover the DEPLOYMENT subscription only; the rest of
# the tenant is covered asynchronously by the DINE policy in tenant_grants.tf.
resource "azurerm_role_assignment" "reader" {
  scope                = local.rbac_scope
  role_definition_name = "Reader"
  principal_id         = local.mi_principal_id
}

resource "azurerm_role_assignment" "blob_contributor" {
  scope                = local.rbac_scope
  role_definition_name = "Storage Blob Data Contributor"
  principal_id         = local.mi_principal_id
}

resource "azurerm_role_assignment" "log_analytics_reader" {
  scope                = local.rbac_scope
  role_definition_name = "Log Analytics Reader"
  principal_id         = local.mi_principal_id
}

# Microsoft Graph application permissions for the managed identity are NOT here:
# they require directory privilege (Global Admin / Privileged Role Administrator)
# to assign, not just subscription Owner. See graph_roles.tf (gated by
# enable_graph_permissions, default on) and the runbook.

# ---------------------------------------------------------------------------
# Log Analytics workspace + diagnostic settings for blob audit logs.
# azure_activity.py queries the StorageBlobLogs table in a Log Analytics
# workspace. This module always creates the workspace (the connector's query
# destination); each storage account in monitored_storage_account_ids gets a
# diagnostic setting on its blob service routing StorageRead/Write/Delete here.
# Register this workspace's ID with the connector so it knows where to query.
# ---------------------------------------------------------------------------
resource "azurerm_log_analytics_workspace" "audit" {
  name                = "law-${local.name}"
  resource_group_name = azurerm_resource_group.main.name
  location            = azurerm_resource_group.main.location
  sku                 = "PerGB2018"
  retention_in_days   = var.log_analytics_retention_days
  tags                = local.common_tags
}

resource "azurerm_monitor_diagnostic_setting" "blob_audit" {
  for_each                   = toset(var.monitored_storage_account_ids)
  name                       = "fortidspm-blob-audit"
  target_resource_id         = "${each.value}/blobServices/default"
  log_analytics_workspace_id = azurerm_log_analytics_workspace.audit.id

  enabled_log {
    category = "StorageRead"
  }
  enabled_log {
    category = "StorageWrite"
  }
  enabled_log {
    category = "StorageDelete"
  }
}
resource "lacework_fortidspm_deployment_status" "this" {
  count = var.report_deployment_status ? 1 : 0

  intg_guid     = local.integration.lacework_integration_guid
  deployment_id = local.integration.deployment_id
  status        = "succeeded"

  region {
    name                  = local.location
    status                = "succeeded"
    instance_id           = azurerm_virtual_machine.main.id
    private_ip            = azurerm_network_interface.main.private_ip_address
    identity_principal_id = local.mi_principal_id
    nat_gateway_public_ip = one(azurerm_public_ip.nat[*].ip_address)
  }
}

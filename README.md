# kitchen-azurerm

[![Gem Version](https://img.shields.io/gem/v/kitchen-azurerm.svg)](https://rubygems.org/gems/kitchen-azurerm)
[![Lint, Unit & Integration Tests](https://github.com/test-kitchen/kitchen-azurerm/actions/workflows/lint.yml/badge.svg)](https://github.com/test-kitchen/kitchen-azurerm/actions/workflows/lint.yml)

A [Test Kitchen](https://kitchen.ci/) driver for Microsoft Azure.

Test Kitchen builds a throwaway machine, converges your configuration code on
it, runs your tests, and destroys it. This driver makes that throwaway machine
an Azure virtual machine, so you can test against the same platform you deploy
to. It talks to the Azure Resource Manager REST API directly and depends only
on the Ruby standard library to do so.

Tested on Windows, macOS, and Linux. If you hit a problem on your platform,
please raise an issue.

> This documentation uses [Cinc Workstation](https://cinc.sh/) and the `cinc`
> commands throughout. Everything here works identically with Chef Workstation —
> see [Using with Chef](#using-with-chef).

---

## Contents

- [Requirements](#requirements)
- [Installation](#installation)
- [Quick start](#quick-start)
- [Authentication](#authentication)
- [Configuration reference](#configuration-reference)
- [Export to Azure Compute Gallery](#export-to-azure-compute-gallery)
- [Build and validate images with Azure VM Image Builder](#build-and-validate-images-with-azure-vm-image-builder)
- [Other commands](#other-commands)
- [Common setups](#common-setups)
- [Finding an image URN](#finding-an-image-urn)
- [Troubleshooting](#troubleshooting)
- [Using with Chef](#using-with-chef)
- [Contributing](#contributing)
- [Author](#author)
- [License and Copyright](#license-and-copyright)

---

## Requirements

- Ruby 3.1 or newer (already satisfied if you use Cinc Workstation)
- An active Azure subscription — you can [start for free](https://azure.microsoft.com/en-us/free/)
  or use an [MSDN subscription](https://azure.microsoft.com/en-us/pricing/member-offers/msdn-benefits/)
- A way to authenticate to it, with rights to create resources. A service
  principal with the Contributor role is the usual choice; see
  [Authentication](#authentication) for the alternatives.

The [Azure CLI](https://learn.microsoft.com/cli/azure/install-azure-cli) is not
required at run time, but the quick start uses it to create the service
principal and to look up images.

## Installation

This driver ships with [Cinc
Workstation](https://cinc.sh/start/workstation/), which is the simplest way to
get Test Kitchen and its plugins in one package. It also ships with [Chef
Workstation](https://www.chef.io/downloads/tools/workstation).

To install it yourself, add it to your `Gemfile`:

```ruby
gem "kitchen-azurerm"
```

then `bundle install`. Or install the gem directly:

```shell
gem install kitchen-azurerm
```

## Quick start

### 1. Create a service principal

The driver needs an identity with Contributor rights on the subscription you
want to deploy into. After `az login`:

```bash
az ad sp create-for-rbac --name "kitchen-azurerm" \
  --role "Contributor" \
  --scopes "/subscriptions/xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx"
```

which prints:

```json
{
  "appId": "xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx",
  "displayName": "kitchen-azurerm",
  "password": "xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx",
  "tenant": "xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx"
}
```

**Save the `password` now** — Azure will not show it again. You need four
values: the subscription ID, `appId` (the client ID), `password` (the client
secret), and `tenant`.

> Organizational (Entra ID) account and password authentication is no longer
> supported. If you are setting this up for CI, prefer [workload identity
> federation](#workload-identity-federation) and skip the secret entirely.

### 2. Store the credentials

Create `~/.azure/credentials`, with one section per subscription ID. **Save it
as UTF-8.**

```ini
[your-azure-subscription-id-here]
client_id = "your-azure-client-id-here"
client_secret = "your-client-secret-here"
tenant_id = "your-azure-tenant-id-here"
```

Or use environment variables, which take precedence over the file but cannot
describe more than one subscription:

```bash
export AZURE_CLIENT_ID="your-azure-client-id-here"
export AZURE_CLIENT_SECRET="your-client-secret-here"
export AZURE_TENANT_ID="your-azure-tenant-id-here"
```

### 3. Write your `kitchen.yml`

```yaml
---
driver:
  name: azurerm
  subscription_id: <%= ENV["AZURE_SUBSCRIPTION_ID"] %>
  location: westeurope
  machine_size: Standard_D2s_v3

transport:
  ssh_key: ~/.ssh/id_kitchen-azurerm

provisioner:
  name: cinc_infra

verifier:
  name: cinc_auditor

platforms:
  - name: ubuntu-22.04

suites:
  - name: default
```

If the SSH key does not exist at the path you give, Test Kitchen creates it.
When `ssh_key` is set, Test Kitchen uses it in preference to any password.

### 4. Run it

```bash
cinc kitchen test
```

Or step through it:

```bash
cinc kitchen create    # deploy the resource group and VM
cinc kitchen converge  # apply your configuration
cinc kitchen verify    # run your tests
cinc kitchen destroy   # delete the resource group
```

`cinc kitchen list` shows what is configured and what state it is in:

```text
Instance            Driver   Provisioner  Verifier     Transport  Last Action    Last Error
default-ubuntu-2204 Azurerm  CincInfra    CincAuditor  Ssh        <Not Created>  <None>
```

## Authentication

The driver picks an authentication method from whatever resolves, in this
order:

| Method | Configure with | Use when |
| --- | --- | --- |
| Workload identity federation | `AZURE_FEDERATED_TOKEN_FILE` + `AZURE_CLIENT_ID` + `AZURE_TENANT_ID` | CI — GitHub Actions, GitLab, Azure DevOps, AKS. No secret to store. |
| Service principal | `AZURE_CLIENT_ID` + `AZURE_CLIENT_SECRET` + `AZURE_TENANT_ID`, or the credentials file | A long-lived secret you manage yourself. |
| Managed identity | `AZURE_CLIENT_ID` for a user-assigned identity, `AZURE_USE_MSI=1` for a system-assigned one | Running on an Azure VM or in AKS. |
| Azure CLI | `az login` | Local development. |

Values come from the environment first, then the matching subscription section
of the credentials file.

### Workload identity federation

This is the method to prefer in CI. Rather than storing a secret, your CI
platform issues a short-lived signed assertion which Azure exchanges for an
access token, so there is no credential in your repository or your CI settings
to leak, rotate, or accidentally print.

Set up a [federated credential](https://learn.microsoft.com/entra/workload-id/workload-identity-federation)
trusting your repository, then in GitHub Actions:

```yaml
permissions:
  id-token: write
  contents: read

steps:
  - uses: azure/login@v2
    with:
      client-id: ${{ secrets.AZURE_CLIENT_ID }}
      tenant-id: ${{ secrets.AZURE_TENANT_ID }}
      subscription-id: ${{ secrets.AZURE_SUBSCRIPTION_ID }}
  - run: bundle exec kitchen test
```

`azure/login` writes the assertion to a file and exports
`AZURE_FEDERATED_TOKEN_FILE`, `AZURE_CLIENT_ID` and `AZURE_TENANT_ID`, which is
all this driver needs. Nothing in `kitchen.yml` changes.

The assertion is re-read from disk on every token request, so a long
`kitchen test` run keeps working when the platform rotates it.

`AZURE_AUTHORITY_HOST` is honoured if your platform sets it, as AKS does.

### Managed identity

On an Azure VM or in AKS, set `AZURE_CLIENT_ID` to the user-assigned identity's
client ID, or `AZURE_USE_MSI=1` to use the system-assigned identity. Tokens come
from the instance metadata service; no tenant is required.

## Configuration reference

All options below are set under the `driver:` key in `kitchen.yml`, or per platform under `platforms[].driver:`.

### Required

| Option | Default | Description |
| --- | --- | --- |
| `subscription_id` | from credentials file / `AZURE_SUBSCRIPTION_ID` | Azure subscription to deploy into. |
| `location` | *none* | Azure region, e.g. `westeurope`. Required. |
| `machine_size` | *none* | VM size, e.g. `Standard_D2s_v3`. Required. |

### Image

Set one of `image_urn` or `image_id`.

| Option | Default | Description |
| --- | --- | --- |
| `image_urn` | `Canonical:0001-com-ubuntu-server-jammy:22_04-lts-gen2:latest` | Marketplace image, as `Publisher:Offer:Sku:Version`. See [Finding an image URN](#finding-an-image-urn). |
| `image_id` | `""` | Resource ID of a private managed image or an Azure Compute Gallery image version. |
| `plan` | *unset* | Purchase plan for a Marketplace image that requires one. A hash accepting `name`, `product`, `publisher`, and `promotion_code`. |

### Virtual machine

| Option | Default | Description |
| --- | --- | --- |
| `vm_name` | `nil` | Explicit VM name. Generated from `vm_prefix` if unset. |
| `vm_prefix` | `"tk-"` | Prefix for the generated VM name. |
| `vm_tags` | `{}` | Tags applied to the VM. |
| `trusted_launch` | `false` | Request Azure Trusted Launch with Secure Boot and vTPM. Requires a compatible Gen2 image and VM size. |
| `encryption_at_host` | `false` | Request Azure encryption at host for OS, data and temporary disk data on a supported VM size. |
| `username` | `"azure"` | Admin username created on the VM. |
| `password` | *generated* | Admin password. A random one is generated if unset. |
| `custom_data` | `""` | Custom data passed to the VM, as a string or a path to a file. |
| `use_fqdn_hostname` | `false` | Connect using the FQDN rather than the IP address. |
| `store_deployment_credentials_in_state` | `true` | Persist the generated credentials in the Test Kitchen state file. |
| `spot_instance` | `false` | Use a Spot VM. |
| `spot_eviction_policy` | `Deallocate` | Use `Deallocate` to stop the VM or `Delete` to remove it after eviction. |
| `spot_max_price` | `-1` | Maximum hourly price in USD. `-1` sets the cap to the on-demand price. |

### Disks

| Option | Default | Description |
| --- | --- | --- |
| `use_ephemeral_osdisk` | `false` | Use an ephemeral OS disk, which is faster and cheaper but lost on deallocation. |
| `os_disk_size_gb` | *image default* | Size of the OS disk in GB. Must be at least the image's own size. |
| `storage_account_type` | `"StandardSSD_LRS"` | Managed disk type, e.g. `StandardSSD_LRS`, `Premium_LRS`. |
| `data_disks` | `nil` | Array of data disks to attach, each a hash with `lun` and `disk_size_gb`. |
| `format_data_disks` | `false` | Format and mount attached data disks. Windows only. |
| `format_data_disks_powershell_script` | `false` | Custom PowerShell script used to format the data disks. |

All deployments use managed disks. Azure retired unmanaged disks on 31 March 2026.

### Networking

| Option | Default | Description |
| --- | --- | --- |
| `vnet_id` | `""` | Resource ID of an existing virtual network. Leave unset to create one. |
| `subnet_id` | `""` | Subnet to attach to: either its name within `vnet_id`, or its full resource ID. |
| `nic_name` | `""` | Name of an existing network interface to attach. |
| `public_ip` | `false` | Assign a public IP address. Required unless you reach the VM over ExpressRoute or a VPN. |
| `public_ip_sku` | `"Standard"` | Public IP SKU. Azure retired the `Basic` SKU on 30 September 2025. |
| `nsg_id` | `""` | Resource ID of an existing network security group to attach to the network interface. When unset, one is created for you. |
| `open_ports` | `[]` | Extra inbound TCP ports to open, on top of the transport's own port. |

Standard SKU public IPs are closed to inbound traffic unless a network security
group allows it. When the driver creates a public IP and you have not supplied
`nsg_id`, it also creates a security group allowing inbound TCP on the port your
transport uses - 22 for SSH, 5985 and 5986 for WinRM - plus anything in
`open_ports`. Those rules allow any source address, matching the connectivity a
Basic SKU public IP used to provide. To restrict the source, create your own
security group and pass it as `nsg_id`.

### Resource group

| Option | Default | Description |
| --- | --- | --- |
| `azure_resource_group_name` | derived | Name of the resource group created for the run. |
| `azure_resource_group_prefix` | `"kitchen-"` | Prefix for the generated resource group name. |
| `azure_resource_group_suffix` | `""` | Suffix for the generated resource group name. |
| `explicit_resource_group_name` | `nil` | Deploy into an existing resource group instead of creating one. |
| `resource_group_tags` | `{}` | Tags applied to a resource group the driver creates. |
| `destroy_explicit_resource_group` | `true` | Delete the explicit resource group on destroy. Set to `false` when deploying into a shared group. |
| `destroy_explicit_resource_group_tags` | `true` | Remove the tags the driver added to an explicit resource group on destroy. |
| `destroy_resource_group_contents` | `false` | Delete the resource group's contents rather than the group itself. |

### Identity

| Option | Default | Description |
| --- | --- | --- |
| `system_assigned_identity` | `false` | Enable a system-assigned managed identity on the VM. |
| `user_assigned_identities` | `[]` | Array of user-assigned managed identity resource IDs. |

### Key Vault

| Option | Default | Description |
| --- | --- | --- |
| `secret_url` | `""` | URL of a Key Vault certificate to install on the VM. |
| `vault_name` | `""` | Name of the Key Vault holding it. |
| `vault_resource_group` | `""` | Resource group containing the vault. |

### ARM templates

| Option | Default | Description |
| --- | --- | --- |
| `pre_deployment_template` | `""` | Path to an ARM template deployed before the VM. |
| `pre_deployment_parameters` | `{}` | Parameters for the pre-deployment template. |
| `post_deployment_template` | `""` | Path to an ARM template deployed after the VM. |
| `post_deployment_parameters` | `{}` | Parameters for the post-deployment template. |

### Environment and behaviour

| Option | Default | Description |
| --- | --- | --- |
| `azure_environment` | `"Azure"` | Cloud to target: `Azure`, `AzureUSGovernment`, `AzureChina`, `AzureGermanCloud`. See [Government and sovereign clouds](#government-and-sovereign-clouds). |
| `boot_diagnostics_enabled` | `true` | Enable managed boot diagnostics on the VM. |
| `winrm_powershell_script` | `false` | Custom PowerShell script used to configure WinRM. Windows only. |
| `deployment_sleep` | `10` | Seconds to wait between polls of the deployment status. |
| `azure_api_retries` | `5` | Number of times to retry a failed Azure API call. |

### Retired settings

These settings are still accepted so that an existing `kitchen.yml` keeps
loading, but Azure retirements have made them inoperable. The driver logs a
warning and ignores them.

| Option | Retired because |
| --- | --- |
| `use_managed_disks` | Azure retired unmanaged disks on 31 March 2026. Every deployment now uses managed disks. |
| `image_url` | Deploying from a VHD URL required unmanaged disks. Use `image_id` with a managed image or an Azure Compute Gallery image instead. |
| `os_type` | Only ever applied to `image_url` deployments. |
| `existing_storage_account_blob_url` | OS disks are no longer placed in a storage account you supply. |
| `existing_storage_account_container` | As above. |

## Export to Azure Compute Gallery

Export a provisioned Canonical Ubuntu 22.04 LTS Gen2 x64 Marketplace VM with
Standard security, one persistent managed OS disk, and platform-managed
encryption. Create a private **Generalized** Linux Gen2 x64 image definition
with Standard security in an Azure Compute Gallery outside the source resource
group. Reserve a fresh version in that definition for each export.
Kitchen requires Azure to confirm private sharing explicitly. If the Gallery
does not report a permission or reports conflicting sharing settings, export
stops before submitting a version. Regional inclusion in `latest` also prevents
handoff, even when the global setting excludes the version.

Set `export_gallery_version_id` **before creating the source**. Kitchen records
the Azure VM unique ID and managed OS disk ID at creation and checks both
again before capture and handoff. Recreate older instances before starting
a new export. An older journal can still restore the source, reconcile a
submitted version and clean up owned resources. If Kitchen cannot prove
which guest checks ran, inspect any submitted version and use a fresh version
for the next attempt.

| Export setting | Default | Purpose |
| --- | --- | --- |
| `export_gallery_version_id` | Required for export | Full resource ID of an unused version. |
| `export_prepare_script` | Required for export | Project-owned Bash script to clean the copy. |
| `export_replication_regions` | Source region | Additional Azure region names. |
| `export_timeout` | `3600` | Polling budget in seconds. Source recovery can take additional time. |
| `export_journal_directory` | `~/.kitchen/azurerm-exports` | Persistent directory shared by trusted runners. |

```yaml
driver:
  name: azurerm
  export_gallery_version_id: /subscriptions/SUBSCRIPTION/resourceGroups/IMAGE_GROUP/providers/Microsoft.Compute/galleries/GALLERY/images/IMAGE/versions/1.0.0
  export_prepare_script: scripts/prepare-image.sh
  export_replication_regions: [eastus, westus]
  export_timeout: 3600
```

Set `export_prepare_script` to a project-owned Bash script relative to the
Kitchen project. Kitchen runs it as root via Azure Managed Run Command on an
isolated disposable copy. The script must exit successfully after removing the
build account and its access, removing SSH host keys, resetting the machine ID,
and clearing cloud-init and Azure provisioning state. Remove application
credentials and other build-specific data from the copy before handing it off.
The script runs with Bash error and pipeline checks enabled. Remove the build
account’s SSH keys and Azure provisioning data, including `/var/lib/waagent/ovf-env.xml`.
See [Microsoft’s Linux deprovisioning guidance](https://learn.microsoft.com/en-us/azure/virtual-machines/generalize).
Keep secrets out of the script because Azure stores its contents in the Run
Command resource. The script receives `KITCHEN_EXPORT_BUILD_USER`.

`export_replication_regions` defaults to the source region. Kitchen always
includes the source region when extra regions are configured. `export_timeout`
sets the polling budget. Source recovery has at least 120 seconds after an interruption.

The export principal needs resource-group-scoped access to read power and
network state, gracefully stop and start the original VM, manage the temporary
snapshot, disk, VM and network resources, run the preparation command, and
deallocate and generalise the capture VM. On the destination resource group it
needs Gallery, definition and version reads, version write, and ARM operation
status reads. It needs permission to list its effective actions for both
groups. Azure still evaluates deny assignments, policies and quotas when it
processes the requests. The Gallery's RBAC grants also apply to the new version.
[Permissions and asynchronous operations](https://learn.microsoft.com/azure/azure-resource-manager/management/async-operations#permission-for-tracking-async-status)

The publication hook was tested with Core commit `79755792`. That revision
does not invalidate an earlier verification on every interrupted lifecycle
action or lock snapshot export against publication. Serialise lifecycle
commands and run verification again after interrupted changes.
Each verified publication belongs to the original Kitchen session and
successful verification action. Use a fresh version after re-verifying. A
snapshot export cannot satisfy verified publication, even for the same VM.
Check the commands available in your installation. The development version
string alone does not identify these capabilities.

- To retain the source, run `kitchen test INSTANCE --destroy=never` followed
  by `kitchen publish INSTANCE`.
- For a new build, `kitchen build INSTANCE` first destroys any previous
  instance, verifies the new source, publishes it and destroys it after success.
- If publication times out during a build, keep the verified source, state
  file, journal and version. Resume with `kitchen publish INSTANCE`. Run
  `kitchen destroy INSTANCE` after successful publication. Repeating
  `kitchen build` would destroy the source needed for recovery.
- If Core reports pending cleanup after successful publication, finish with
  `kitchen destroy INSTANCE`. Kitchen checks the saved VM and OS disk identities
  before emptying or deleting the group. If the source is missing, replaced
  or unreadable, cleanup stops. Keep the state file and inspect the resource
  group before taking further action.

If an explicit resource group is configured with both
`destroy_explicit_resource_group: false` and
`destroy_resource_group_contents: false`, use the retained-source workflow
with `kitchen publish`. Automatic build cleanup cannot remove that VM.
Kitchen reports the conflict and keeps the source state pending. Check who
owns the resources before changing any deletion settings.

To snapshot the existing VM on Test Kitchen 4.2.1, run
`kitchen package INSTANCE` with an exact instance name. This skips verified
publication. Core builds exposing `kitchen snapshot export INSTANCE` use the
same driver hook. Kitchen prints the exact Gallery version ID and this command
once Azure acknowledges publication.

```sh
az sig image-version show --ids VERSION_RESOURCE_ID --expand ReplicationStatus
```

Wait for Kitchen to report readiness after regional replication, restoration of
a running source and cleanup. Kitchen leaves stopped and deallocated sources
in their original power state. It excludes the version from `latest` and
leaves it in the Gallery after `kitchen destroy`. Use the printed version ID
as `driver.image_id` on a fresh Kitchen instance with fresh SSH
credentials.

After a timeout or interruption, resume with the same version through
`publish`, `package` or `snapshot export` as appropriate. Keep the journal
in place. It defaults to `~/.kitchen/azurerm-exports`. Set `export_journal_directory` to use a shared
directory with file locking when different runners operate on the same source
or destination. Coordinate version reservations with external Gallery writers.
If Azure's response was lost and the version is still missing, Kitchen keeps
the attempt pending until Azure reports an outcome. When Azure explicitly
throttles a write, wait for the reported delay and repeat the same export.
If Kitchen restored the source without confirming a snapshot, repeat the
same export to finish cleanup, then choose a fresh version. To publish another
artifact after a completed attempt, configure an unused version. The Gallery
owner manages sharing and retirement.

Keep journals writable only by trusted runners. An interrupted cleanup can
remove owned resources without Gallery access. Kitchen then checks the version
again before reporting success. Restore read access if this check fails.
A completed journal cannot republish a replacement VM or recreate a deleted
version. Choose a fresh version for a new build.

### Check a published version

```sh
kitchen publish status INSTANCE --artifact-id="$GALLERY_VERSION_ID" --json
```

The status command reads provisioning, regional replication, exclusion from
`latest`, and Gallery sharing mode. It works after the source VM has been
destroyed. If the parent Gallery is inaccessible or omits
sharing permissions, visibility remains unknown. Private mode uses Azure RBAC,
so the Gallery owner manages access.
The scan status is unknown because the Gallery version provides no machine
scan evidence.

## Build and validate images with Azure VM Image Builder

For repeatable Linux image builds, use the
[Azure VM Image Builder example](examples/image-builder-linux.json) with a
pinned source Gallery version. It runs your customisation and validation
commands in Azure and distributes the image only after validation succeeds.
The output is a new exact version, excluded from `latest`.

Deploy the template to an Image Builder resource group. Provide an existing
user-assigned managed identity, an Image Builder-compatible subnet, a readable
generalised Linux source version and an unused destination version in a
compatible private Gallery image definition. Grant the identity only the
source read, destination write and network permissions needed by Image
Builder. Pass `targetRegions` as an array of objects such as
`[{"name":"westeurope","replicaCount":1}]`. Provide non-empty
`customizationCommands` and `validationCommands` arrays of shell commands.
Keep credentials out of those commands. Supply the template parameters via
an ARM parameter file. Both `sourceVersion` and `destinationVersion` take an
object like this example. Provide distinct versions. ARM validates all three
integer components before deployment and builds each full version ID.

```json
{
  "subscriptionId": "00000000-1111-2222-3333-444444444444",
  "resourceGroup": "images",
  "gallery": "private_gallery",
  "image": "jammy",
  "major": 1,
  "minor": 2,
  "patch": 3
}
```

```sh
az deployment group create --resource-group "$BUILD_GROUP" \
  --template-file examples/image-builder-linux.json --parameters @image-build.parameters.json
az image builder run --resource-group "$BUILD_GROUP" --name "$TEMPLATE_NAME"
az image builder show --resource-group "$BUILD_GROUP" --name "$TEMPLATE_NAME" --query lastRunStatus
az image builder show-runs --resource-group "$BUILD_GROUP" \
  --name "$TEMPLATE_NAME" --output-name gallery
```

Confirm the run output’s artifact ID matches the requested destination exactly.
After the run succeeds, use that version as `driver.image_id` on
a fresh Kitchen instance once replication completes.
Enable `trusted_launch: true` when the image and VM size support it, and
`encryption_at_host: true` when the size and subscription support it. The
export workflow above currently supports Standard-security source VMs.

To assess a candidate with Microsoft Defender for Cloud, deploy a validation
VM from the exact Gallery version in a subscription with Defender CSPM or
Defender for Servers Plan 2 and agentless machine scanning enabled. Allow up
to 24 hours for the scheduled scan. Record the VM assessment against the
exact image version before promoting it. Image Builder's in-guest checks run
during the build and can block distribution. Defender findings belong to the
validation VM.

- [Azure VM Image Builder template reference](https://learn.microsoft.com/en-us/azure/virtual-machines/linux/image-builder-json)
- [Azure Trusted Launch](https://learn.microsoft.com/en-us/azure/virtual-machines/trusted-launch/)
- [Microsoft Defender agentless scanning](https://learn.microsoft.com/en-us/azure/defender-for-cloud/enable-agentless-scanning-vms)

## Other commands

### `kitchen doctor`

Checks the configuration and the credentials up front, rather than letting a
deployment discover the problem for you:

```bash
cinc kitchen doctor default-ubuntu-2204
```

A failed create is usually one of two things — a required setting nobody filled
in, or credentials that do not work. Both otherwise surface as an Azure error
partway through `kitchen create`, once the resource group already exists.

It reports every problem it finds rather than stopping at the first, and exits
non-zero when there is one:

```text
-----> The doctor is in
>>>>>> kitchen-azurerm: location is not set. It has no default: give it the Azure region to deploy into, e.g. eastus.
>>>>>> kitchen-azurerm: machine_size is not set. It has no default: give it the VM size to deploy, e.g. Standard_D2s_v3.
```

Once `subscription_id`, `location`, and `machine_size` are all set, it goes on
to read the subscription itself. That proves the credentials work *and* that
they reach the subscription you configured — a resource group check cannot,
because Azure answers 404 both for a subscription that does not exist and for
one that merely has no such group:

```text
-----> The doctor is in
>>>>>> kitchen-azurerm: Azure rejected the request (AuthorizationFailed: The client does not have authorization to perform action 'Microsoft.Resources/subscriptions/read' over scope '/subscriptions/xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx'). Check the credentials, and that they can reach subscription xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx.
```

Test Kitchen doctors only the first instance unless you name one or pass
`--all`. Since these checks are about configuration and credentials rather than
any particular instance, the first one is normally all you need.

### `kitchen list --live`

Asks Azure what power state each virtual machine is actually in, rather than
reporting only the last action Test Kitchen took:

```bash
cinc kitchen list --live
```

```text
Instance             Driver   Provisioner  Verifier     Transport  Last Action  Last Error  Live Status
default-ubuntu-2204  Azurerm  CincInfra    CincAuditor  Ssh        Converged    <None>      deallocated
```

The live status is Azure's own power state — `running`, `starting`, `stopping`,
`stopped`, `deallocating`, or `deallocated` — plus `not_created` when the state
file names no virtual machine, and `unknown` when Azure could not be reached,
no longer has the machine, or answered with a state this driver does not
recognise. In the last case the message carries Azure's own wording.

This is how a deallocated or hand-deleted VM shows up: Test Kitchen still
believes the instance is `Converged`, because from its point of view nothing has
happened since. It is also the quickest way to find instances that are still
running up a bill.

Unlike `kitchen create` and `kitchen destroy`, this does not retry: it sits
behind an interactive command, and waiting out the retry budget on every
unreachable instance would be worse than saying so promptly.

## Common setups

Each of these shows only the parts that matter — combine them with the quick
start's `kitchen.yml` as needed. Any `driver:` setting can be given at the top
level or per platform under `platforms[].driver:`.

### Windows over WinRM

The VM enables itself for remote access at deployment time. This example also
uses an [ephemeral OS
disk](https://learn.microsoft.com/azure/virtual-machines/ephemeral-os-disks),
which is faster and cheaper but lost when the VM is deallocated, and tags both
the VM and its resource group.

```yaml
---
driver:
  name: azurerm
  subscription_id: <%= ENV["AZURE_SUBSCRIPTION_ID"] %>
  location: westeurope
  machine_size: Standard_DS2_v2

provisioner:
  name: cinc_infra

verifier:
  name: cinc_auditor

platforms:
  - name: windows-2022
    driver:
      image_urn: MicrosoftWindowsServer:WindowsServer:2022-Datacenter-smalldisk:latest
      use_ephemeral_osdisk: true
      resource_group_tags:
        project: My Cool Project
        contact: me@somewhere.com
      vm_tags:
        my_tag: its value
        another_tag: its awesome value
    transport:
      name: winrm

suites:
  - name: default
```

### Running instances concurrently

Each machine is created in its own Azure resource group, so instances share no
lifecycle and can be built in parallel:

```bash
cinc kitchen test --concurrency 4
```

Any failure fails the whole run, though resources already being created will
finish being created.

### Deploying into an existing virtual network

Set `vnet_id` and `subnet_id` to place the VM on a network that already exists,
possibly in a different resource group. This is the usual setup when you reach
the VM over ExpressRoute or a VPN rather than a public address.

```yaml
platforms:
  - name: ubuntu-22.04
    driver:
      image_urn: Canonical:0001-com-ubuntu-server-jammy:22_04-lts-gen2:latest
      vnet_id: /subscriptions/xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx/resourceGroups/my-infrastructure/providers/Microsoft.Network/virtualNetworks/my-vnet
      subnet_id: my-subnet
```

`subnet_id` also accepts a full subnet resource ID, which is useful when the
subnet lives somewhere other than `vnet_id`:

```yaml
      subnet_id: /subscriptions/xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx/resourceGroups/my-infrastructure/providers/Microsoft.Network/virtualNetworks/my-vnet/subnets/my-subnet
```

No public IP address is assigned unless you also set `public_ip: true`. When
the subnet sits behind a NAT gateway, or otherwise needs a Standard SKU
address, add:

```yaml
      public_ip: true
      public_ip_sku: Standard
```

Standard SKU public IPs are closed to inbound traffic unless a network security
group allows it — see the note under [Networking](#networking).

### Using a private image

Set `image_id` to the resource ID of a managed image or an Azure Compute
Gallery image version, in place of `image_urn`. The image must already exist.

```yaml
platforms:
  - name: my-custom-image
    driver:
      image_id: /subscriptions/xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx/resourceGroups/my-images/providers/Microsoft.Compute/images/my-image
```

Everything created for the run, including the OS disk, is removed on
`kitchen destroy`.

> Deploying from a VHD URL in a storage account is no longer supported. Azure
> retired unmanaged disks on 31 March 2026 — see [Retired
> settings](#retired-settings).

### Custom data and a larger OS disk

`custom_data` takes either a string or a path to a file, and `os_disk_size_gb`
grows the OS disk beyond the image's own size.

```yaml
platforms:
  - name: ubuntu-22.04
    driver:
      image_urn: Canonical:0001-com-ubuntu-server-jammy:22_04-lts-gen2:latest
      custom_data: cloud-init.txt
      os_disk_size_gb: 128
```

> Custom data is how WinRM gets enabled on non-Nano Windows images, so setting
> `custom_data` yourself is not supported when using the WinRM transport.

### Attaching data disks

Each entry needs a `lun` and a `disk_size_gb`:

```yaml
platforms:
  - name: windows-2022
    driver:
      image_urn: MicrosoftWindowsServer:WindowsServer:2022-Datacenter:latest
      data_disks:
        - lun: 0
          disk_size_gb: 128
        - lun: 1
          disk_size_gb: 128
        - lun: 2
          disk_size_gb: 128
      format_data_disks: true
```

`format_data_disks` runs a PowerShell script at first boot to initialize and
format the disks as NTFS. It has no effect on Linux.

### Managed identities

Any combination of system-assigned and user-assigned identities can be enabled,
and multiple user-assigned identities can be supplied. See the [managed
identities
documentation](https://learn.microsoft.com/entra/identity/managed-identities-azure-resources/overview).

```yaml
platforms:
  - name: ubuntu-22.04
    driver:
      image_urn: Canonical:0001-com-ubuntu-server-jammy:22_04-lts-gen2:latest
      system_assigned_identity: true
      user_assigned_identities:
        - /subscriptions/xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx/resourcegroups/test-kitchen-user/providers/Microsoft.ManagedIdentity/userAssignedIdentities/test-kitchen-user
```

### Installing a Key Vault certificate

```yaml
driver:
  name: azurerm
  subscription_id: <%= ENV["AZURE_SUBSCRIPTION_ID"] %>
  location: centralus
  machine_size: Standard_D2s_v3
  secret_url: https://YOUR-VAULT.vault.azure.net/secrets/YOUR-SECRET/YOUR-VERSION
  vault_name: YOUR-VAULT-NAME
  vault_resource_group: YOUR-VAULT-RESOURCE-GROUP

transport:
  name: winrm
  elevated: true

provisioner:
  name: cinc_infra

platforms:
  - name: windows-2022
    driver:
      image_urn: MicrosoftWindowsServer:WindowsServer:2022-Datacenter:latest

suites:
  - name: default
```

### ARM templates before and after the VM

`pre_deployment_template` runs an ARM template before the system under test is
created; `post_deployment_template` runs one after. Both deploy into the same
resource group as the VM, so both are torn down by `kitchen destroy`.

```yaml
driver:
  name: azurerm
  subscription_id: <%= ENV["AZURE_SUBSCRIPTION_ID"] %>
  location: westeurope
  machine_size: Standard_D2s_v3
  pre_deployment_template: predeploy.json
  pre_deployment_parameters:
    test_parameter: This is a test.
  post_deployment_template: postdeploy.json
  post_deployment_parameters:
    test_parameter: This is a test.
```

A minimal `predeploy.json`:

```json
{
  "$schema": "https://schema.management.azure.com/schemas/2015-01-01/deploymentTemplate.json#",
  "contentVersion": "1.0.0.0",
  "parameters": {
    "test_parameter": {
      "type": "string",
      "defaultValue": ""
    }
  },
  "variables": {},
  "resources": [],
  "outputs": {
    "parameter testing": {
      "type": "string",
      "value": "[parameters('test_parameter')]"
    }
  }
}
```

A post-deployment template runs against the VM that was just created, so it can
reference it — for example to attach an extension. Use the `vmName` the driver
reports, and declare the dependency:

```json
"dependsOn": [
  "[concat('Microsoft.Compute/virtualMachines/', parameters('vmName'))]"
]
```

### Government and sovereign clouds

Set `azure_environment` to target a cloud other than global Azure. Valid values
are `Azure`, `AzureUSGovernment`, `AzureChina`, and `AzureGermanCloud`.

```yaml
---
driver:
  name: azurerm
  subscription_id: <%= ENV["AZURE_SUBSCRIPTION_ID"] %>
  azure_environment: AzureUSGovernment
  location: usgoviowa
  machine_size: Standard_D2_v2

provisioner:
  name: cinc_infra

verifier:
  name: cinc_auditor

platforms:
  - name: ubuntu-22.04
    driver:
      image_urn: Canonical:0001-com-ubuntu-server-jammy:22_04-lts-gen2:latest
    transport:
      ssh_key: ~/.ssh/id_kitchen-azurerm

suites:
  - name: default
```

### Azure Spot VMs

Set `spot_instance: true` to use a Spot VM. Azure can evict the VM when it
needs capacity.

```yaml
driver:
  name: azurerm
  spot_instance: true
  spot_eviction_policy: Delete
  spot_max_price: -1
```

With `use_ephemeral_osdisk: true`, the driver sets the eviction policy to
`Delete` and reports the change.

## Finding an image URN

An `image_urn` has four parts — `Publisher:Offer:Sku:Version`. All four must be
given, though the last can be `latest` to always take the newest version.

List the offers a publisher has in your region:

```bash
az vm image list --location westeurope --publisher Canonical \
  --all --output table
```

```text
Architecture  Offer                            Publisher  Sku               Version         Urn
------------  -------------------------------  ---------  ----------------  --------------  ----------------------------------------------------------------------------
x64           0001-com-ubuntu-server-jammy     Canonical  22_04-lts-gen2    22.04.202401161 Canonical:0001-com-ubuntu-server-jammy:22_04-lts-gen2:22.04.202401161
x64           0001-com-ubuntu-server-noble     Canonical  24_04-lts-gen2    24.04.202404230 Canonical:0001-com-ubuntu-server-noble:24_04-lts-gen2:24.04.202404230
```

Take the `Urn` column and replace the version with `latest` if you want the
newest each run. Drop `--all` for a much shorter list of current images, and
add `--offer` to narrow further.

## Troubleshooting

**`kitchen create` fails immediately with an authentication error.**
Run [`cinc kitchen doctor`](#kitchen-doctor) first — it reads the subscription
with whatever credentials resolved and reports exactly what Azure said. Then
check which method is actually being picked — see [Authentication](#authentication).
The environment wins over `~/.azure/credentials`, so a stale `AZURE_CLIENT_ID`
exported in your shell will silently override the file. Confirm the service
principal still has Contributor on the subscription in `subscription_id`.

**The credentials file is ignored.**
It must be saved as UTF-8, and the section header is the bare subscription ID
in square brackets, with no quotes.

**The deployment succeeds but Test Kitchen cannot connect.**
Almost always the network. If you set `public_ip: false`, you need
ExpressRoute, a VPN, or a jump host to reach the VM at all. If you have a
public IP, remember Standard SKU addresses are closed by default: the driver
creates a security group opening your transport's port only when it creates the
public IP *and* you have not supplied `nsg_id`. Supply `open_ports` for anything
extra.

**`The requested size for resource is currently not available in location`.**
The `machine_size` is not offered in that region, or your subscription has no
quota for it. `az vm list-skus --location westeurope --size Standard_D --output table`
shows what is available.

**A Key Vault certificate is not installed and no error is raised.**
Check the option name. It is `vault_resource_group` — `vault_group_name` is not
a real setting and is silently ignored.

**An option in my `kitchen.yml` has no effect.**
Check it against [Retired settings](#retired-settings). Those are still accepted
so old configuration keeps loading, but the driver logs a warning and ignores
them.

**Resources are left behind after a failed run.**
A `kitchen test` that fails partway can leave the resource group in place.
`cinc kitchen destroy` removes it. If you deployed into an existing group with
`explicit_resource_group_name` and `destroy_explicit_resource_group: false`,
nothing is deleted by design — clean up in the portal.

## Using with Chef

This driver is not tied to Cinc. It provisions Azure resources and does not
itself install either distribution — that is the provisioner's job. The
examples above use Cinc Workstation and the `cinc_infra` provisioner; with
[Chef Workstation](https://www.chef.io/downloads/tools/workstation) run
`kitchen` instead of `cinc kitchen`, and substitute the plugin names:

| Cinc | Chef |
| --- | --- |
| `cinc kitchen test` | `kitchen test` |
| `cinc_infra` provisioner | `chef_infra` provisioner |
| `cinc_auditor` verifier | `inspec` verifier |

```yaml
provisioner:
  name: chef_infra

verifier:
  name: inspec
```

No driver configuration changes are needed.

## Contributing

Contributions to the project are welcome via submitting Pull Requests. See
[CONTRIBUTING.md](CONTRIBUTING.md) for development setup, how to run the tests,
and the release process.

## Author

Stuart Preston

## License and Copyright

Copyright 2015-2021, Chef Software, Inc.

```text
Licensed under the Apache License, Version 2.0 (the "License");
you may not use this file except in compliance with the License.
You may obtain a copy of the License at

    http://www.apache.org/licenses/LICENSE-2.0

Unless required by applicable law or agreed to in writing, software
distributed under the License is distributed on an "AS IS" BASIS,
WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
See the License for the specific language governing permissions and
limitations under the License.
```

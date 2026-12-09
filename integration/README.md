# Integration suites

The unit suite stubs HTTP at the wire, so it can prove the driver *sends* the
right request but never that Azure accepts it. These suites close that gap: each
one deploys a real virtual machine and asserts, on the instance, that the driver
configured it the way the suite asked for.

They are not part of `rake default`. They deploy real resources and cost real
money.

## What each suite covers

| Suite | What it proves |
| --- | --- |
| `default` | Create, converge and destroy with an SSH key, a public IP and a generated security group. |
| `password` | With no `ssh_key`, the driver generates a password and stores it in state. |
| `tags` | `vm_tags` reach the virtual machine, read back from instance metadata. |
| `data-disks` | Both configured data disks are attached at the requested sizes. |
| `custom-data` | `custom_data` reaches cloud-init and runs. |
| `identity` | A system-assigned identity is attached and can mint ARM tokens. |
| `os-disk` | `os_disk_size_gb`, `storage_account_type` and `open_ports`. |
| `fqdn` | `use_fqdn_hostname` connects over the DNS name rather than the address. |
| `long-prefix` | A `vm_prefix` longer than three characters still yields names Azure accepts. |
| `pre-post-deploy` | `pre_deployment_template` and `post_deployment_template`. |
| `winrm` | The Windows path: custom-data bootstrap, unattend content, WinRM listeners. |
| `format-data-disks` | `format_data_disks` initialises and NTFS-formats a raw disk. |

## Running them

You need a subscription, credentials with rights to create resources (see
[Authentication](../README.md#authentication)), and enough vCPU quota in the
target region for four `Standard_B1s` instances at once.

```sh
bundle install
export AZURE_SUBSCRIPTION_ID=...
cd integration
bundle exec kitchen list
bundle exec kitchen test default-ubuntu-2204
```

Or from the repository root:

```sh
bundle exec rake integration:test      # everything
bundle exec rake integration:destroy   # clean up after a failed run
```

`kitchen test` destroys on success. It leaves the instance up on failure so you
can log in and look, so **run `kitchen destroy` when you are done** — or
`rake integration:destroy`, which does it for every suite.

### Settings

| Variable | Default | Purpose |
| --- | --- | --- |
| `AZURE_SUBSCRIPTION_ID` | *none* | Required. |
| `KITCHEN_AZURE_LOCATION` | `eastus` | Region to deploy into. |
| `KITCHEN_SSH_KEY` | `~/.ssh/id_kitchen_azurerm` | Private key to use. The driver generates one if the file does not exist. |
| `KITCHEN_RUN_ID` | `local` | Tagged onto every resource group, so a leaked one can be traced back to the run that made it. |

## Concurrency and quota

The suites run four at a time by default. A fresh subscription is often capped
at 10 vCPU in a region, and the two Windows suites use `Standard_B2s` (2 vCPU
each), so raising `--concurrency` much past four tends to fail with
`OperationNotAllowed` rather than run faster.

## In CI

`.github/workflows/integration.yml` runs these weekly against `main`, and on
demand through **Actions → Integration Tests → Run workflow**. It is never
triggered by a pull request: secrets are not available to forks, and every run
costs money.

CI authenticates with workload identity federation. The workflow refreshes the
short-lived GitHub OIDC assertion during tests and cleanup so the driver's
`Azure::WorkloadIdentityToken` can exchange it for an Entra ID access token.

It needs three repository secrets, and a federated credential on the app
registration scoped to this repository:

| Secret | Value |
| --- | --- |
| `AZURE_SUBSCRIPTION_ID` | Subscription to deploy into. |
| `AZURE_TENANT_ID` | Directory the app registration lives in. |
| `AZURE_CLIENT_ID` | Application (client) ID. No secret is needed. |

## Adding a suite

Add it to `kitchen.yml` with a script in `scripts/`. The shell provisioner
transfers and runs the script over the configured transport. A non-zero exit
fails the suite. For checks that need Kitchen state or Azure's control plane,
add an assertion in [`azurerm_integration.rb`](lib/kitchen/verifier/azurerm_integration.rb).
Keep each suite focused on one behaviour.

## Azure Compute Gallery round trip

Use a dedicated private Generalized Linux Gen2 x64 definition with Standard
security, an Azure CLI session and driver credentials for the test
subscription, and three unused version numbers. Each run leaves two published
versions for the Gallery owner to retain or retire.

```sh
export AZURE_SUBSCRIPTION_ID=...
export KITCHEN_GALLERY_DEFINITION_ID=/subscriptions/.../resourceGroups/.../providers/Microsoft.Compute/galleries/.../images/...
export KITCHEN_GALLERY_VERSION_PREFIX=1.42
bash integration/gallery-round-trip.sh
```

The harness provisions source instances, exports from running and stopped
sources, and checks restoration, failed preparation, a version collision and
cleanup. It destroys both sources before creating the three image consumers.
Two consumers use the same version to check independent machine IDs and SSH
host keys. Each consumer must accept the fresh key, reject the build key and
run the retained fixture without provisioning again. The harness prints a
working directory containing the Kitchen state, journal and evidence.

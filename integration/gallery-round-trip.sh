#!/usr/bin/env bash
set -euo pipefail

: "${AZURE_SUBSCRIPTION_ID:?Set the subscription for the test VMs}"
: "${KITCHEN_GALLERY_DEFINITION_ID:?Set a dedicated private Linux Gen2 image definition ID}"
: "${KITCHEN_GALLERY_VERSION_PREFIX:?Set two fresh version components, such as 1.42}"
[[ "$KITCHEN_GALLERY_VERSION_PREFIX" =~ ^[0-9]+\.[0-9]+$ ]]
command -v az >/dev/null
az account show --subscription "$AZURE_SUBSCRIPTION_ID" --output none

repo=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
export BUNDLE_GEMFILE="${BUNDLE_GEMFILE:-$repo/Gemfile}"
export KITCHEN_GALLERY_LOCATION="${KITCHEN_AZURE_LOCATION:-eastus}"
export KITCHEN_GALLERY_SIZE="${KITCHEN_AZURE_MACHINE_SIZE:-Standard_B2s}"
export KITCHEN_GALLERY_RUNNING_ID="$KITCHEN_GALLERY_DEFINITION_ID/versions/$KITCHEN_GALLERY_VERSION_PREFIX.0"
export KITCHEN_GALLERY_STOPPED_ID="$KITCHEN_GALLERY_DEFINITION_ID/versions/$KITCHEN_GALLERY_VERSION_PREFIX.1"
export KITCHEN_GALLERY_FAILED_ID="$KITCHEN_GALLERY_DEFINITION_ID/versions/$KITCHEN_GALLERY_VERSION_PREFIX.2"

work=$(mktemp -d "${TMPDIR:-/tmp}/kitchen-gallery.XXXXXX")
echo "Kitchen project and export journal: $work"
cd "$work"
trap 'code=$?; if (( code != 0 )); then echo "Round trip failed. State and keys remain in $work for recovery." >&2; fi' EXIT

ssh-keygen -q -t ed25519 -N "" -f "$work/build-key"
ssh-keygen -q -t ed25519 -N "" -f "$work/fresh-key"
cp "$repo/integration/scripts/prepare-gallery-image.sh" prepare.sh
cp "$repo/integration/scripts/gallery-fixture.sh" fixture.sh
printf '%s\n' 'exit 9' > failed-prepare.sh
cat > kitchen.yml <<'YAML'
---
# <% require "json" %>
driver:
  name: azurerm
  subscription_id: <%= ENV.fetch("AZURE_SUBSCRIPTION_ID").to_json %>
  location: <%= ENV.fetch("KITCHEN_GALLERY_LOCATION").to_json %>
  machine_size: <%= ENV.fetch("KITCHEN_GALLERY_SIZE").to_json %>
  azure_resource_group_prefix: kitchengallery-
  azure_resource_group_suffix: <%= "-#{File.basename(Dir.pwd).split(".").last}".to_json %>
  image_urn: Canonical:0001-com-ubuntu-server-jammy:22_04-lts-gen2:latest
  username: buildkitchen
  export_journal_directory: <%= File.join(Dir.pwd, "exports").to_json %>
  export_gallery_version_id: <%= ENV.fetch("KITCHEN_GALLERY_ACTIVE_ID", ENV.fetch("KITCHEN_GALLERY_RUNNING_ID")).to_json %>
  export_prepare_script: <%= ENV.fetch("KITCHEN_GALLERY_PREPARATION", "prepare.sh").to_json %>
transport:
  name: ssh
  ssh_key: <%= File.join(Dir.pwd, "build-key").to_json %>
provisioner:
  name: shell
  script: fixture.sh
platforms:
  - name: jammy
suites:
  - name: running
  - name: stopped
  - name: consumer-one
    driver:
      username: freshkitchen
      image_id: <%= ENV.fetch("KITCHEN_GALLERY_RUNNING_ID").to_json %>
    transport:
      ssh_key: <%= File.join(Dir.pwd, "fresh-key").to_json %>
  - name: consumer-two
    driver:
      username: freshkitchen
      image_id: <%= ENV.fetch("KITCHEN_GALLERY_RUNNING_ID").to_json %>
    transport:
      ssh_key: <%= File.join(Dir.pwd, "fresh-key").to_json %>
  - name: consumer-stopped
    driver:
      username: freshkitchen
      image_id: <%= ENV.fetch("KITCHEN_GALLERY_STOPPED_ID").to_json %>
    transport:
      ssh_key: <%= File.join(Dir.pwd, "fresh-key").to_json %>
YAML

kitchen() {
  bundle exec kitchen "$@"
}

state() {
  bundle exec ruby -ryaml -e 'puts YAML.safe_load_file(ARGV.fetch(0)).fetch(ARGV.fetch(1))' ".kitchen/$1.yml" "$2"
}

vm_id() {
  local instance=$1
  printf '/subscriptions/%s/resourceGroups/%s/providers/Microsoft.Compute/virtualMachines/%s\n' \
    "$AZURE_SUBSCRIPTION_ID" "$(state "$instance" azure_resource_group_name)" "$(state "$instance" vm_name)"
}

ssh_guest() {
  local instance=$1 key=$2 user=$3 command=$4
  ssh -o BatchMode=yes -o IdentitiesOnly=yes -o ConnectTimeout=10 \
    -o "UserKnownHostsFile=$work/$instance.known_hosts" -o StrictHostKeyChecking=accept-new \
    -i "$work/$key" "$user@$(state "$instance" hostname)" "$command"
}

assert_power() {
  local instance=$1 power=$2
  local actual
  actual=$(az vm get-instance-view --ids "$(vm_id "$instance")" \
    --query "instanceView.statuses[?starts_with(code, 'PowerState/')].code | [0]" -o tsv)
  [[ "$actual" == "PowerState/$power" ]]
}

assert_clean() {
  local group=$1
  local resources
  resources=$(az resource list --subscription "$AZURE_SUBSCRIPTION_ID" --resource-group "$group" \
    --tag kitchen-export-id --query '[].id' -o tsv)
  [[ -z "$resources" ]]
}

destroy_source() {
  local instance=$1 group=$2
  kitchen destroy "$instance"
  az group wait --subscription "$AZURE_SUBSCRIPTION_ID" --name "$group" --deleted
}

kitchen converge running-jammy
running_group=$(state running-jammy azure_resource_group_name)
original_identity=$(ssh_guest running-jammy build-key buildkitchen 'cat /etc/machine-id')
original_host_key=$(ssh_guest running-jammy build-key buildkitchen 'cut -d " " -f2 /etc/ssh/ssh_host_ed25519_key.pub')

if KITCHEN_GALLERY_ACTIVE_ID="$KITCHEN_GALLERY_FAILED_ID" KITCHEN_GALLERY_PREPARATION=failed-prepare.sh \
  kitchen package running-jammy > failed-preparation.log 2>&1; then
  echo "A failed preparation unexpectedly published a version" >&2
  exit 1
fi
grep -F 'The preparation script failed' failed-preparation.log
assert_power running-jammy running
assert_clean "$running_group"

kitchen package running-jammy
assert_power running-jammy running
[[ "$(ssh_guest running-jammy build-key buildkitchen 'cat /etc/machine-id')" == "$original_identity" ]]
assert_clean "$running_group"
destroy_source running-jammy "$running_group"
az sig image-version show --ids "$KITCHEN_GALLERY_RUNNING_ID" --expand ReplicationStatus --output none

kitchen converge stopped-jammy
stopped_group=$(state stopped-jammy azure_resource_group_name)
az vm stop --ids "$(vm_id stopped-jammy)"
assert_power stopped-jammy stopped
if kitchen package stopped-jammy > version-collision.log 2>&1; then
  echo "An unrelated source unexpectedly overwrote the running version" >&2
  exit 1
fi
grep -F 'Azure Gallery version already exists' version-collision.log
assert_power stopped-jammy stopped
KITCHEN_GALLERY_ACTIVE_ID="$KITCHEN_GALLERY_STOPPED_ID" kitchen package stopped-jammy
assert_power stopped-jammy stopped
assert_clean "$stopped_group"
destroy_source stopped-jammy "$stopped_group"

for instance in consumer-one-jammy consumer-two-jammy consumer-stopped-jammy; do
  kitchen create "$instance"
  ssh_guest "$instance" fresh-key freshkitchen 'cloud-init status --wait' >/dev/null
  [[ "$(ssh_guest "$instance" fresh-key freshkitchen /usr/local/bin/kitchen-gallery-fixture)" == kitchen-gallery-provisioned ]]
  ssh_guest "$instance" fresh-key freshkitchen 'cat /etc/machine-id' > "$instance.machine-id"
  ssh_guest "$instance" fresh-key freshkitchen 'cut -d " " -f2 /etc/ssh/ssh_host_ed25519_key.pub' > "$instance.host-key"
  grep -Eq '^[0-9a-f]{32}$' "$instance.machine-id"
  test -s "$instance.host-key"
  for account in buildkitchen freshkitchen; do
    if ssh_guest "$instance" build-key "$account" true 2> "$instance.$account.ssh-error"; then
      echo "The build key unexpectedly worked for $account on $instance" >&2
      exit 1
    fi
    grep -F 'Permission denied' "$instance.$account.ssh-error"
  done
  kitchen destroy "$instance"
done

[[ "$(cat consumer-one-jammy.machine-id)" != "$original_identity" ]]
[[ "$(cat consumer-two-jammy.machine-id)" != "$original_identity" ]]
[[ "$(cat consumer-one-jammy.host-key)" != "$original_host_key" ]]
[[ "$(cat consumer-two-jammy.host-key)" != "$original_host_key" ]]
if cmp -s consumer-one-jammy.machine-id consumer-two-jammy.machine-id ||
   cmp -s consumer-one-jammy.host-key consumer-two-jammy.host-key; then
  echo "Consumers share a machine ID or SSH host key" >&2
  exit 1
fi

echo "Gallery round trip passed. The Gallery owner retains $KITCHEN_GALLERY_RUNNING_ID and $KITCHEN_GALLERY_STOPPED_ID."

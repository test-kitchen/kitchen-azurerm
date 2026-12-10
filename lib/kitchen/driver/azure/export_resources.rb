module Kitchen
  module Driver
    module Azure
      # Names and ARM definitions for the temporary resources owned by one export.
      class ExportResources
        DISK_API = "2025-01-02".freeze

        def initialize(source_group, export_id)
          @source_group = source_group
          @export_id = export_id
        end

        def id(kind)
          provider, type, suffix = {
            "snapshot" => %w{Compute snapshots snap},
            "disk" => %w{Compute disks os},
            "nsg" => %w{Network networkSecurityGroups nsg},
            "vnet" => %w{Network virtualNetworks net},
            "nic" => %w{Network networkInterfaces nic},
            "vm" => %w{Compute virtualMachines vm},
          }.fetch(kind.to_s)
          "#{@source_group}/providers/Microsoft.#{provider}/#{type}/tkexp-#{@export_id}-#{suffix}"
        end

        def api(kind)
          case kind.to_s
          when "snapshot", "disk" then DISK_API
          when "nsg", "vnet", "nic" then ArmClient::NETWORK_API_VERSION
          else ArmClient::COMPUTE_API_VERSION
          end
        end

        # Yields resources in dependency order, leaving creation and recovery to the exporter.
        def each_copy_resource(size)
          yield(:disk, "creationData" => { "createOption" => "Copy", "sourceResourceId" => id(:snapshot) },
            "osType" => "Linux", "hyperVGeneration" => "V2", "networkAccessPolicy" => "DenyAll", "publicNetworkAccess" => "Disabled")
          yield(:nsg, "securityRules" => [deny_rule("Inbound"), deny_rule("Outbound")])
          yield(:vnet, "addressSpace" => { "addressPrefixes" => ["10.190.0.0/24"] },
            "subnets" => [{ "name" => "preparation", "properties" => {
              "addressPrefix" => "10.190.0.0/24", "defaultOutboundAccess" => false,
              "networkSecurityGroup" => { "id" => id(:nsg) }
            } }])
          yield(:nic, "ipConfigurations" => [{ "name" => "internal", "properties" => {
                            "subnet" => { "id" => "#{id(:vnet)}/subnets/preparation" }, "privateIPAllocationMethod" => "Dynamic"
                          } }])
          yield(:vm, "hardwareProfile" => { "vmSize" => size },
            "storageProfile" => {
              "osDisk" => {
                "name" => id(:disk).split("/").last,
                "osType" => "Linux",
                "createOption" => "Attach",
                "managedDisk" => { "id" => id(:disk) },
                "deleteOption" => "Detach",
              },
            },
            "networkProfile" => { "networkInterfaces" => [{ "id" => id(:nic),
                                                            "properties" => { "deleteOption" => "Detach", "primary" => true } }] })
        end

        private

        def deny_rule(direction)
          {
            "name" => "Deny#{direction}", "properties" => {
              "priority" => 100, "direction" => direction, "access" => "Deny", "protocol" => "*",
              "sourcePortRange" => "*", "destinationPortRange" => "*",
              "sourceAddressPrefix" => "*", "destinationAddressPrefix" => "*"
            }
          }
        end
      end
    end
  end
end

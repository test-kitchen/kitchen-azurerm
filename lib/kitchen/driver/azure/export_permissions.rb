module Kitchen
  module Driver
    module Azure
      # Checks the effective actions on each resource group before stopping a source.
      class ExportPermissions
        PERMISSIONS_API = "2022-04-01".freeze
        SOURCE_ACTIONS = %w{
          Microsoft.Compute/virtualMachines/read
          Microsoft.Compute/virtualMachines/write
          Microsoft.Compute/virtualMachines/delete
          Microsoft.Compute/virtualMachines/instanceView/read
          Microsoft.Compute/virtualMachines/powerOff/action
          Microsoft.Compute/virtualMachines/start/action
          Microsoft.Compute/virtualMachines/deallocate/action
          Microsoft.Compute/virtualMachines/generalize/action
          Microsoft.Compute/virtualMachines/runCommands/read
          Microsoft.Compute/virtualMachines/runCommands/write
          Microsoft.Compute/disks/read
          Microsoft.Compute/disks/write
          Microsoft.Compute/disks/delete
          Microsoft.Compute/snapshots/read
          Microsoft.Compute/snapshots/write
          Microsoft.Compute/snapshots/delete
          Microsoft.Compute/locations/operations/read
          Microsoft.Compute/locations/diskOperations/read
          Microsoft.Network/networkInterfaces/read
          Microsoft.Network/networkInterfaces/write
          Microsoft.Network/networkInterfaces/delete
          Microsoft.Network/networkInterfaces/join/action
          Microsoft.Network/networkSecurityGroups/read
          Microsoft.Network/networkSecurityGroups/write
          Microsoft.Network/networkSecurityGroups/delete
          Microsoft.Network/networkSecurityGroups/join/action
          Microsoft.Network/virtualNetworks/read
          Microsoft.Network/virtualNetworks/write
          Microsoft.Network/virtualNetworks/delete
          Microsoft.Network/virtualNetworks/subnets/join/action
          Microsoft.Network/publicIPAddresses/read
          Microsoft.Network/locations/operations/read
        }.freeze
        DESTINATION_ACTIONS = %w{
          Microsoft.Compute/galleries/read
          Microsoft.Compute/galleries/images/read
          Microsoft.Compute/galleries/images/versions/read
          Microsoft.Compute/galleries/images/versions/write
          Microsoft.Compute/locations/operations/read
        }.freeze

        def initialize(client)
          @client = client
        end

        def check(source_group, destination_group)
          check_permissions(source_group, SOURCE_ACTIONS)
          check_permissions(destination_group, DESTINATION_ACTIONS)
        end

        private

        def check_permissions(scope, actions)
          path = "#{scope}/providers/Microsoft.Authorization/permissions"
          page = @client.export_request(:get, path, api_version: PERMISSIONS_API).json
          grants = []
          loop do
            grants.concat(Array(page.fetch("value")))
            continuation = page["nextLink"]
            break if continuation.to_s.empty?

            page = @client.export_operation(continuation, continuation: true).json
          end

          missing = actions.reject do |action|
            grants.any? do |grant|
              Array(grant["actions"]).any? { |pattern| permission_match?(pattern, action) } &&
                Array(grant["notActions"]).none? { |pattern| permission_match?(pattern, action) }
            end
          end
          return if missing.empty?

          raise Kitchen::UserError, "Azure export requires resource-group permissions on #{scope}: #{missing.join(", ")}"
        end

        def permission_match?(pattern, action)
          expression = Regexp.escape(pattern).gsub('\\*', ".*")
          action.match?(/\A#{expression}\z/i)
        end
      end
    end
  end
end

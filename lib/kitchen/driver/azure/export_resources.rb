module Kitchen
  module Driver
    module Azure
      # Names and ARM definitions for the temporary resources owned by one export.
      class ExportResources
        DISK_API = "2025-01-02".freeze

        TAG = "kitchen-export-id".freeze

        extend Forwardable
        def_delegators :@session, :get, :record, :save, :observed, :wait_for

        def initialize(session, source_group)
          @session = session
          @operations = session.operations
          @source_group = source_group
          @export_id = session.record.fetch("id")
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

        def tags
          { TAG => record.fetch("id") }
        end

        def owned?(resource)
          resource && resource.dig("tags", TAG) == @export_id
        end

        def assert_owned!(resource, id)
          raise Kitchen::UserError, "Azure export ownership cannot be confirmed for #{id}" unless owned?(resource)
        end

        def assert_owned_vm!
          vm = id(:vm)
          assert_owned!(get(vm), vm)
        end

        def ensure_resource(kind, properties)
          id = id(kind)
          api = api(kind)
          unless record.dig("operations", id)
            raise ExportFailed, "Azure export resource name collision: #{id}" if get(id, api_version: api)

            save("resources" => record.fetch("resources") | [kind.to_s])
          end
          body = { "location" => record.fetch("location"), "tags" => tags, "properties" => properties }
          @operations.submit(id, :put, id, api_version: api, body:, headers: { "If-None-Match" => "*" })
          wait_for("provisioning of #{kind}") do
            ready = @operations.poll(id)
            resource = get(id, api_version: api)
            if resource
              assert_owned!(resource, id)
              state = resource.dig("properties", "provisioningState")
              observed("#{kind} #{state}") if %w{Creating Updating Succeeded Failed Canceled Cancelled}.include?(state)
              if ExportSession::TERMINAL_STATES.include?(state)
                @operations.remember(id, { "accepted" => true, "done" => true, "failed" => state })
                raise ExportFailed, "Azure could not provision #{kind}: #{state}"
              end

              if state == "Succeeded" && ready
                @operations.remember(id, { "accepted" => true, "done" => true }) unless record.dig("operations", id, "done")
                true
              end
            end
          end
        end

        def cleanup
          record.fetch("resources").reverse_each do |kind|
            wait_for("cleanup of #{kind}") { remove_resource(kind, id(kind), api(kind)) }
          end
        end

        private

        def remove_resource(kind, id, api)
          create = record.dig("operations", id)
          return true unless create
          return false unless @operations.poll(id, accept_failure: true)

          current = get(id, api_version: api)
          deletion = "delete-#{kind}"
          if current
            assert_owned!(current, id)
            state = current.dig("properties", "provisioningState")
            return false if %w{Creating Updating}.include?(state)
            return false unless @operations.poll(deletion, accept_failure: true)

            @operations.submit(deletion, :delete, id, api_version: api, allow_repeat: true, allow: [404])
            false
          else
            # A lost PUT response and a missing GET cannot prove Azure did
            # not accept the resource. Keep it in the recovery journal.
            return false if !record.dig("operations", id, "done") && !record.dig("operations", deletion)

            @operations.poll(deletion, accept_failure: true, deletion_confirmed: true)
          end
        end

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

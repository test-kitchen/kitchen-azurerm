module Kitchen
  module Driver
    module Azure
      # Reconnects to the restored source, including on Core versions where
      # package reads the state file without saving a changed address.
      class SourceConnection
        IDENTITY = %i{server_id azure_vm_id azure_os_disk_id uuid vm_name azure_resource_group_name subscription_id azure_environment instance_session_id}.freeze

        def initialize(client, instance, state, config)
          @client = client
          @instance = instance
          @state = state
          @config = config
        end

        def call(vm)
          hostname = resolve_hostname(vm)
          raise Kitchen::UserError, "Azure did not report a source address after restart" if hostname.to_s.empty?

          save_hostname(hostname)
          reconnect
        end

        private

        def resolve_hostname(vm)
          nic = primary(vm.fetch("properties").fetch("networkProfile").fetch("networkInterfaces"))
          address = primary(network_properties(nic).fetch("ipConfigurations")).fetch("properties")
          return address["privateIPAddress"] unless address["publicIPAddress"]

          public_ip = network_properties(address.fetch("publicIPAddress"))
          @config[:use_fqdn_hostname] ? public_ip.dig("dnsSettings", "fqdn") : public_ip["ipAddress"]
        end

        def primary(items)
          items.find { |item| item.dig("properties", "primary") } || items.first
        end

        def network_properties(resource)
          id = resource.fetch("id")
          network = @client.export_request(:get, id, api_version: ArmClient::NETWORK_API_VERSION).json
          unless id.is_a?(String) && !id.empty? && network.is_a?(Hash) && id.casecmp?(network["id"].to_s) &&
              network["properties"].is_a?(Hash)
            raise Kitchen::UserError, "Azure did not confirm the requested source network resource"
          end

          network.fetch("properties")
        end

        def save_hostname(hostname)
          file = Kitchen::StateFile.new(@config[:kitchen_root] || Dir.pwd, @instance.name)
          current = file.read
          unless !current[:instance_session_id].to_s.empty? && IDENTITY.all? { |key| current[key] == @state[key] }
            raise Kitchen::UserError, "Kitchen state changed during Azure export"
          end

          return if current[:hostname] == hostname && @state[:hostname] == hostname

          current[:hostname] = hostname
          if file.respond_to?(:write_atomically)
            file.write_atomically(current)
          else
            file.write(current)
          end
          @state[:hostname] = hostname
        end

        def reconnect
          # A build can retain a dead SSH session at an unchanged address.
          @instance.transport.cleanup!
          @instance.transport.connection(@state).wait_until_ready
        rescue ::StandardError
          raise Kitchen::UserError, "Could not reconnect to the restored Azure source. Check transport access and retry", cause: nil
        end
      end
    end
  end
end

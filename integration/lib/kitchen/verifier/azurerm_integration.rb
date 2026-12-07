require "kitchen/verifier/base"
require "kitchen/driver/azure_credentials"

module Kitchen
  module Verifier
    # Checks Azure resources and Kitchen state without logging credentials.
    class AzurermIntegration < Base
      kitchen_verifier_api_version 1

      DISK_API_VERSION = "2025-01-02".freeze

      def call(state)
        case instance.suite.name
        when "password"
          raise ActionFailed, "No generated password in Kitchen state" if state[:password].to_s.empty?
        when "fqdn"
          verify_fqdn(state)
        when "os-disk"
          verify_os_disk_settings(state)
        when "pre-post-deploy"
          verify_deployment_resources(state)
        end
      end

      private

      def verify_fqdn(state)
        address = arm_client(state).public_ip(state.fetch(:azure_resource_group_name), "publicip")
        fqdn = address.dig("properties", "dnsSettings", "fqdn")
        return if fqdn && state[:hostname] == fqdn

        raise ActionFailed, "Kitchen did not connect using the Azure public IP's FQDN"
      end

      def verify_os_disk_settings(state)
        client = arm_client(state)
        vm_id = "#{resource_group_id(state)}/providers/Microsoft.Compute/virtualMachines/#{state.fetch(:vm_name)}"
        vm = get_resource(client, vm_id, Driver::Azure::ArmClient::COMPUTE_API_VERSION)
        disk_id = vm.dig("properties", "storageProfile", "osDisk", "managedDisk", "id")
        disk = get_resource(client, disk_id, DISK_API_VERSION)
        storage_type = disk.dig("sku", "name")
        raise ActionFailed, "Expected Premium_LRS OS disk, got #{storage_type.inspect}" unless storage_type == "Premium_LRS"

        nic_id = vm.dig("properties", "networkProfile", "networkInterfaces", 0, "id")
        nic = get_resource(client, nic_id, Driver::Azure::ArmClient::NETWORK_API_VERSION)
        nsg_id = nic.dig("properties", "networkSecurityGroup", "id")
        nsg = get_resource(client, nsg_id, Driver::Azure::ArmClient::NETWORK_API_VERSION)
        open_ports = nsg.fetch("properties").fetch("securityRules").filter_map do |rule|
          properties = rule.fetch("properties")
          if properties.values_at("direction", "access", "protocol") == %w{Inbound Allow Tcp}
            properties["destinationPortRange"]
          end
        end
        missing = %w{80 443} - open_ports
        raise ActionFailed, "NSG is missing inbound TCP ports #{missing.join(", ")}" unless missing.empty?
      end

      def verify_deployment_resources(state)
        client = arm_client(state)
        %w{pre-deploy post-deploy}.each do |phase|
          nsg_id = "#{resource_group_id(state)}/providers/Microsoft.Network/networkSecurityGroups/kitchen-#{phase}-nsg"
          get_resource(client, nsg_id, Driver::Azure::ArmClient::NETWORK_API_VERSION)
        end
      end

      def resource_group_id(state)
        "/subscriptions/#{state.fetch(:subscription_id)}/resourceGroups/#{state.fetch(:azure_resource_group_name)}"
      end

      def arm_client(state)
        Driver::AzureCredentials.new(subscription_id: state.fetch(:subscription_id),
          environment: state.fetch(:azure_environment)).arm_client
      end

      def get_resource(client, id, api_version)
        raise ActionFailed, "Expected an Azure resource ID" if id.to_s.empty?

        response = Driver::Azure::Http.request(method: :get,
          url: "#{client.environment.resource_manager_url.chomp("/")}#{id}?api-version=#{api_version}",
          headers: { "Authorization" => client.token_provider.authorization_header })
        raise ActionFailed, "Azure returned HTTP #{response.status} for #{id}" unless response.success?

        response.json
      end
    end
  end
end

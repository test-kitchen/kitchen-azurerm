module Kitchen
  module Driver
    module Azure
      # Bind an export to the machine Kitchen created, independently of the
      # resource name, which Azure allows a different VM to reuse.
      class ExportIdentity
        def self.record!(client, state, source_id)
          source = read!(client, source_id)
          state[:azure_vm_id] = source.fetch("source_vm_id")
          state[:azure_os_disk_id] = source.fetch("source_disk")
        end

        def self.read!(client, source_id)
          response = client.export_request(:get, source_id)
          vm = response.json
          unless response.status == 200 && vm.is_a?(Hash) && source_id.casecmp?(vm["id"].to_s)
            raise Kitchen::UserError, "Azure did not return the deployed VM"
          end

          vm_id = vm.dig("properties", "vmId")
          disk = vm.dig("properties", "storageProfile", "osDisk", "managedDisk", "id")
          unless [vm_id, disk].all? { |id| id.is_a?(String) && !id.empty? }
            raise Kitchen::UserError, "Gallery export requires the deployed VM identity and a managed OS disk"
          end

          { "source_vm_id" => vm_id, "source_disk" => disk }
        rescue TypeError
          raise Kitchen::UserError, "Azure returned malformed VM identity information", cause: nil
        end

        def initialize(state, verification: nil)
          @verification = verification
          @vm_id = state[:azure_vm_id]
          @disk = state[:azure_os_disk_id]
          @session = state[:instance_session_id]
        end

        def evidence
          return { "mode" => "package", "session" => @session } unless @verification

          { "mode" => "publish", "session" => @session, "verification" => @verification }
        end

        def check!(source)
          unless [@vm_id, @disk, @session].all? { |id| id.is_a?(String) && !id.empty? }
            raise Kitchen::UserError, "Create a new source with export_gallery_version_id configured to record its VM, disk and Kitchen session"
          end
          unless @vm_id.casecmp?(source["source_vm_id"].to_s) && @disk.casecmp?(source["source_disk"].to_s)
            raise Kitchen::UserError, "The Azure VM or OS disk differs from the one Kitchen created"
          end
        end
      end
    end
  end
end

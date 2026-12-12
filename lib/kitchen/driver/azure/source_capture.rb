module Kitchen
  module Driver
    module Azure
      # Checks the guest and restores a running source even if snapshot confirmation fails.
      class SourceCapture
        UNSAFE_CAPTURE = "Snapshot capture did not establish a safe point. Request a new version after cleanup".freeze
        GUEST = %w{canonical 0001-com-ubuntu-server-jammy 22_04-lts-gen2}.freeze

        extend Forwardable
        def_delegators :@session, :get, :record, :save, :power_action, :settle_power, :power_state, :with_recovery_time

        def initialize(session, source_id, restore_connection)
          @session = session
          @source_id = source_id
          @restore_connection = restore_connection
          @logger = session.logger
        end

        def inspect_source
          source = get(@source_id)
          raise Kitchen::UserError, "The saved Azure source VM does not exist: #{@source_id}" unless source

          disk_id = validate_source(source)
          view = get("#{@source_id}/instanceView")
          power = power_state(view)
          unless %w{running stopped deallocated}.include?(power)
            raise Kitchen::UserError, "Azure source must have a stable power state, observed #{power || "unknown"}"
          end
          if view["osVersion"] && !view["osVersion"].start_with?("22.04")
            raise Kitchen::UserError, "The source guest must run Ubuntu 22.04"
          end

          properties = source.fetch("properties")
          location = source.fetch("location")
          unless properties["vmId"].is_a?(String) && !properties["vmId"].empty?
            raise Kitchen::UserError, "Azure did not return a source VM identity"
          end

          {
            "source_vm_id" => properties.fetch("vmId"), "source_disk" => disk_id, "initial_power" => power,
            "location" => location, "size" => properties.fetch("hardwareProfile").fetch("vmSize"),
            "build_user" => properties.fetch("osProfile").fetch("adminUsername")
          }
        end

        def assert_original_source
          current = get(@source_id)
          vm_id = record["source_vm_id"]
          unless vm_id.is_a?(String) && !vm_id.empty? && current&.dig("properties", "vmId") == vm_id
            raise Kitchen::UserError, "The Azure source VM was deleted or replaced"
          end

          current
        end

        def assert_ready
          assert_original_disk
          unless power_state(get("#{@source_id}/instanceView")) == record.fetch("initial_power")
            raise Kitchen::UserError, "Restore the original Azure source power state before continuing"
          end
        end

        def capture_disk(resources)
          @resources = resources
          if record["snapshot_ready"] || record["stage"] != "capture"
            restore_source
            return
          end

          # Older journals can contain a source restart with no confirmed snapshot.
          raise ExportFailed, UNSAFE_CAPTURE if record.dig("operations", "start-source")

          begin
            assert_original_disk
            if record.fetch("initial_power") == "running"
              stop_source
            elsif power_state(get("#{@source_id}/instanceView")) != record.fetch("initial_power")
              raise ExportFailed, "The Azure source power state changed before capture"
            end
            assert_original_disk
            @resources.ensure_resource(:snapshot, "creationData" => { "createOption" => "Copy", "sourceResourceId" => record.fetch("source_disk") },
              "networkAccessPolicy" => "DenyAll", "publicNetworkAccess" => "Disabled")
            save("snapshot_ready" => true)
          rescue ExportOperations::Throttled => e
            if e.key == "stop-source"
              # Azure rejected the shutdown, so there is no restoration to do.
              save("restore" => false)
              raise
            end

            recover_interrupted_capture
            if record["failure"]
              raise Kitchen::UserError, "Azure throttled snapshot capture. #{record.fetch("failure")}"
            end

            raise
          rescue ::StandardError, Interrupt
            if record["restore"] && !record.fetch("operations").key?("stop-source")
              # Authentication failed before dispatch, or Azure rejected the
              # shutdown. No power transition needs to be reversed.
              save("restore" => false)
            else
              recover_interrupted_capture
            end
            raise
          end
          restore_source
        end

        def restore_source
          return unless record["restore"]

          assert_original_source
          operations = record.fetch("operations")
          if operations.key?("stop-source") && !operations.key?("start-source")
            stopped = operations.fetch("stop-source")
            settle_power("stop-source", @source_id, "stopped") unless stopped["failed"]
          end
          power_action("start-source", @source_id, "start", "running")
          @restore_connection.call(assert_original_source)
          save("restore" => false)
          @logger.info("Azure source restored to running and transport checked")
        end

        private

        def stop_source
          if record.fetch("operations").key?("stop-source")
            settle_power("stop-source", @source_id, "stopped")
            return
          end

          unless power_state(get("#{@source_id}/instanceView")) == "running"
            raise Kitchen::UserError, "The Azure source power state changed before shutdown"
          end

          save("restore" => true)
          @session.operations.submit("stop-source", :post, "#{@source_id}/powerOff", query: { "skipShutdown" => "false" })
          settle_power("stop-source", @source_id, "stopped")
        end

        def assert_original_disk
          source = assert_original_source
          disk = source&.dig("properties", "storageProfile", "osDisk", "managedDisk", "id")
          unless disk.is_a?(String) && disk.casecmp?(record.fetch("source_disk"))
            raise Kitchen::UserError, "The Azure source VM or its OS disk was replaced"
          end
        end

        def validate_source(source)
          properties = source.fetch("properties")
          storage = properties.fetch("storageProfile")
          os_disk = storage.fetch("osDisk")
          disk_id = os_disk.dig("managedDisk", "id")
          unless disk_id.is_a?(String) && disk_id.match?(%r{\A/subscriptions/[\da-f-]{36}/resourceGroups/[\w.()-]+/providers/Microsoft\.Compute/disks/[\w.-]+\z}i) &&
              os_disk["diffDiskSettings"].nil? && Array(storage["dataDisks"]).empty? && os_disk["osType"] == "Linux"
            raise Kitchen::UserError, "Azure export requires a persistent managed Linux OS disk and no data disks"
          end

          urn = storage.fetch("imageReference", {}).values_at("publisher", "offer", "sku").map { |value| value.to_s.downcase }
          security = properties.dig("securityProfile", "securityType")
          disk = get(disk_id, api_version: ExportResources::DISK_API)&.fetch("properties", {}) || {}
          user = properties.dig("osProfile", "adminUsername")
          unless urn == GUEST && source["plan"].nil? && user.is_a?(String) && user.match?(/\A[a-z_][a-z0-9_.-]*\z/i) &&
              [nil, "Standard"].include?(security) && disk["hyperVGeneration"] == "V2" &&
              ["", "x64"].include?(disk["architecture"].to_s.downcase) && [nil, "Standard"].include?(disk.dig("securityProfile", "securityType")) &&
              [nil, "EncryptionAtRestWithPlatformKey"].include?(disk.dig("encryption", "type"))
            raise Kitchen::UserError, "Azure export supports the Canonical Ubuntu 22.04 LTS Gen2 x64 Marketplace image with Standard security and platform-managed encryption"
          end

          disk_id
        end

        def recover_interrupted_capture
          # Restore the source after an interruption. The snapshot qualifies
          # for export only if Azure confirms it before restoration.
          with_recovery_time { recover_capture }
        rescue ::StandardError => e
          @logger.error("Azure export #{record.fetch("id")} recovery: #{ExportSession.error_summary(e)}")
        end

        def recover_capture
          return unless record["restore"]

          unless record["snapshot_ready"]
            snapshot = get(@resources.id(:snapshot), api_version: ExportResources::DISK_API) if record.fetch("resources").include?("snapshot")
            if @resources.owned?(snapshot) && snapshot.dig("properties", "provisioningState") == "Succeeded"
              save("snapshot_ready" => true)
            end
          end
        ensure
          if record["restore"]
            begin
              unless record["snapshot_ready"]
                save("failure" => UNSAFE_CAPTURE)
              end
            ensure
              restore_source
            end
          end
        end
      end
    end
  end
end

require "base64" unless defined?(Base64)
require "digest" unless defined?(Digest)
require "securerandom" unless defined?(SecureRandom)
require "shellwords" unless defined?(Shellwords)

require_relative "export_journal"

module Kitchen
  module Driver
    module Azure
      # Exports a private, generalised Gallery version from a disposable copy.
      class GalleryExport
        class Failed < Kitchen::UserError; end

        VERSION_ID = %r{\A/subscriptions/([\da-f-]{36})/resourceGroups/([\w.()-]+)/providers/Microsoft\.Compute/galleries/[\w.-]+/images/[\w.-]+/versions/(\d+\.\d+\.\d+)\z}i
        GALLERY_API = "2024-03-03".freeze
        DISK_API = "2025-01-02".freeze
        PERMISSIONS_API = "2022-04-01".freeze
        TAG = "kitchen-export-id".freeze
        RUN_COMMAND = "prepare-image".freeze
        RUN_COMMAND_API = "2024-11-01".freeze
        POLL_INTERVAL = 10
        GUEST = %w{canonical 0001-com-ubuntu-server-jammy 22_04-lts-gen2}.freeze
        TERMINAL_STATES = %w{Failed Canceled Cancelled}.freeze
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

        # @param client [ArmClient]
        # @param source_id [String]
        # @param config [Hash]
        # @param logger [Logger]
        # @param restore_connection [Proc] checks the original guest after restart.
        def initialize(client:, source_id:, config:, logger:, restore_connection:)
          @client = client
          @source_id = source_id
          @source_group = source_id.split("/providers/", 2).first
          @config = config
          @logger = logger
          @restore_connection = restore_connection
        end

        # Runs or resumes an export and returns the exact usable version ID.
        # @return [String]
        def run
          validate_configuration
          journal = ExportJournal.new(@config.fetch(:export_journal_directory), @client.environment.resource_manager_url.downcase)
          journal.synchronize(@source_id, @destination) do
            @journal = journal
            @deadline = monotonic + @timeout
            @next_progress = monotonic
            run_attempt
          end
        end

        private

        def run_attempt
          begin_attempt unless record
          if record["complete"]
            raise Kitchen::UserError, record["failure"] if record["failure"]

            announce_artifact
            return record.fetch("destination")
          end

          begin
            if record["failure"]
              restore_source
            else
              capture_disk
              prepare_copy
              publish
            end
          rescue Failed => e
            save("failure" => e.message)
          end

          cleanup
          save("complete" => true)
          raise Kitchen::UserError, record["failure"] if record["failure"]

          @logger.info("Azure export #{record.fetch("id")} ready for handoff")
          record.fetch("destination")
        rescue ::StandardError, Interrupt => e
          raise unless record

          detail = "Azure export #{record.fetch("id")} at #{record.fetch("stage")}. " \
            "Last observed Azure state: #{record["observed"] || "none"}. #{e.message}"
          detail += " Version: #{record.fetch("destination")}." if record["acknowledged"]
          detail += " Run the same export to continue. Source restoration is pending." if record["restore"]
          detail += " Run the same export to reconcile remaining work." unless record["complete"] || record["restore"]
          @logger.error(detail)
          raise if e.is_a?(Interrupt)

          raise Kitchen::UserError, detail
        end

        def validate_configuration
          @destination = @config[:export_gallery_version_id].to_s
          match = VERSION_ID.match(@destination)
          unless match && match[3].split(".").all? { |n| n.to_i <= 2_147_483_647 && n.to_i.to_s == n }
            raise Kitchen::UserError, "Set export_gallery_version_id to a full Azure Compute Gallery version ID (major.minor.patch)"
          end

          @definition = @destination.sub(%r{/versions/[^/]+\z}i, "")
          @gallery = @definition.sub(%r{/images/[^/]+\z}i, "")
          @destination_group = @gallery.split(%r{/providers/}i, 2).first
          if @source_group.casecmp?(@destination_group)
            raise Kitchen::UserError, "The export gallery must be outside the source resource group"
          end

          @timeout = Integer(@config.fetch(:export_timeout).to_s, 10, exception: false)
          raise Kitchen::UserError, "export_timeout must be a positive number of seconds" unless @timeout && @timeout > 0
        end

        def read_script
          path = File.expand_path(@config[:export_prepare_script].to_s, @config[:kitchen_root] || Dir.pwd)
          unless File.file?(path) && File.readable?(path)
            raise Kitchen::UserError, "Set export_prepare_script to a readable project-owned Bash script"
          end

          script = File.binread(path)
          if script.strip.empty? || script.include?("\0") || script.bytesize > 24_000
            raise Kitchen::UserError, "export_prepare_script must be a non-empty text file of at most 24000 bytes"
          end

          script
        end

        def begin_attempt
          @script = read_script
          source = get(@source_id)
          raise Kitchen::UserError, "The saved Azure source VM does not exist: #{@source_id}" unless source

          disk_id = validate_source(source)
          validate_destination
          check_permissions(@source_group, SOURCE_ACTIONS)
          check_permissions(@destination_group, DESTINATION_ACTIONS)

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
          regions = requested_regions(location)
          @journal.start(
            "id" => SecureRandom.hex(12), "destination" => @destination, "source" => @source_id,
            "source_vm_id" => properties.fetch("vmId"), "source_disk" => disk_id, "initial_power" => power,
            "location" => location, "regions" => regions, "size" => properties.fetch("hardwareProfile").fetch("vmSize"),
            "build_user" => properties.fetch("osProfile").fetch("adminUsername"),
            "script_digest" => Digest::SHA256.hexdigest(@script), "stage" => "capture", "operations" => {},
            "resources" => []
          )
          @logger.info("Azure export #{record.fetch("id")} recorded for #{@source_id}")
        end

        def validate_source(source)
          properties = source.fetch("properties")
          storage = properties.fetch("storageProfile")
          os_disk = storage.fetch("osDisk")
          disk_id = os_disk.dig("managedDisk", "id")
          unless disk_id && os_disk["diffDiskSettings"].nil? && Array(storage["dataDisks"]).empty? && os_disk["osType"] == "Linux"
            raise Kitchen::UserError, "Azure export requires a persistent managed Linux OS disk and no data disks"
          end

          urn = storage.fetch("imageReference", {}).values_at("publisher", "offer", "sku").map { |value| value.to_s.downcase }
          security = properties.dig("securityProfile", "securityType")
          disk = get(disk_id, api_version: DISK_API)&.fetch("properties", {}) || {}
          unless urn == GUEST && source["plan"].nil? && properties.dig("osProfile", "adminUsername") &&
              [nil, "Standard"].include?(security) && disk["hyperVGeneration"] == "V2" &&
              ["", "x64"].include?(disk["architecture"].to_s.downcase) && [nil, "Standard"].include?(disk.dig("securityProfile", "securityType")) &&
              [nil, "EncryptionAtRestWithPlatformKey"].include?(disk.dig("encryption", "type"))
            raise Kitchen::UserError, "Azure export supports the Canonical Ubuntu 22.04 LTS Gen2 x64 Marketplace image with Standard security and platform-managed encryption"
          end

          disk_id
        end

        def validate_destination
          definition = get(@definition, api_version: GALLERY_API)&.fetch("properties", {}) || {}
          gallery = get(@gallery, api_version: GALLERY_API)
          unless gallery && [nil, "Private"].include?(gallery.dig("properties", "sharingProfile", "permissions"))
            raise Kitchen::UserError, "Azure export requires an existing Gallery shared through Azure RBAC only"
          end

          features = Array(definition["features"])
          security = features.find { |feature| feature["name"].casecmp?("SecurityType") }
          incompatible = features.any? { |feature| !feature["name"].casecmp?("SecurityType") }
          unless definition.values_at("osType", "osState", "hyperVGeneration") == %w{Linux Generalized V2} &&
              ["", "x64"].include?(definition["architecture"].to_s.downcase) && definition["purchasePlan"].nil? &&
              !incompatible && (security.nil? || %w{none standard}.include?(security["value"].to_s.downcase))
            raise Kitchen::UserError, "The Gallery image definition must be Generalized Linux x64 Gen2 with Standard security"
          end

          reject_collision if get(@destination, api_version: GALLERY_API)
        end

        def requested_regions(location)
          configured = @config[:export_replication_regions]
          if configured && (!configured.is_a?(Array) || configured.empty? ||
            configured.any? { |region| !region.is_a?(String) || !region.match?(/\A[a-z0-9]+\z/i) })
            raise Kitchen::UserError, "export_replication_regions must be a list of Azure region names such as eastus"
          end

          ([normalise_region(location)] + Array(configured).map(&:downcase)).uniq
        end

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

        def capture_disk
          if record["snapshot_ready"] || record["stage"] != "capture"
            restore_source
            return
          end

          assert_original_source
          begin
            if record.fetch("initial_power") == "running"
              save("restore" => true)
              power_action("stop-source", @source_id, "powerOff", "stopped")
            elsif power_state(get("#{@source_id}/instanceView")) != record.fetch("initial_power")
              raise Failed, "The Azure source power state changed before capture"
            end
            ensure_resource(:snapshot, "creationData" => { "createOption" => "Copy", "sourceResourceId" => record.fetch("source_disk") },
              "networkAccessPolicy" => "DenyAll", "publicNetworkAccess" => "Disabled")
            save("snapshot_ready" => true)
          rescue ::StandardError, Interrupt
            begin
              # Restore the source after interruption. A snapshot only
              # qualifies for export if Azure confirms it before restoration.
              with_recovery_time { recover_capture }
            rescue ::StandardError => e
              @logger.error("Azure export #{record.fetch("id")} recovery: #{e.message}")
            end
            raise
          end
          restore_source
        end

        def recover_capture
          if record["restore"] && !record["snapshot_ready"] && record.fetch("resources").include?("snapshot")
            snapshot = get(resource_id(:snapshot))
            if snapshot && owned?(snapshot) && snapshot.dig("properties", "provisioningState") == "Succeeded"
              save("snapshot_ready" => true)
            else
              save("failure" => "Snapshot capture did not establish a safe point. Request a new version after cleanup")
            end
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
          @restore_connection.call(get(@source_id))
          save("restore" => false)
          @logger.info("Azure source restored to running and transport checked")
        end

        def assert_original_source
          current = get(@source_id)
          unless current&.dig("properties", "vmId") == record.fetch("source_vm_id")
            raise Kitchen::UserError, "The Azure source VM was deleted or replaced"
          end
        end

        def with_recovery_time
          deadline = @deadline
          @deadline = [deadline, monotonic + 120].max
          yield
        ensure
          @deadline = deadline
        end

        def prepare_copy
          return if record["generalized"]

          save("stage" => "prepare")
          @script ||= read_script unless record.fetch("operations").key?(command_id)
          if @script && Digest::SHA256.hexdigest(@script) != record.fetch("script_digest")
            raise Kitchen::UserError, "Restore the original export_prepare_script before resuming"
          end

          unless record["prepared"]
            create_copy
            prepare_guest
          end
          assert_owned!(get(resource_id(:vm)), resource_id(:vm))
          power_action("deallocate-copy", resource_id(:vm), "deallocate", "deallocated")
          generalize_copy
          save("generalized" => true)
        end

        def generalize_copy
          operation("generalize-copy", :post, "#{resource_id(:vm)}/generalize", allow_repeat: true)
          wait_for("copy generalisation") { poll_operation("generalize-copy") }
        rescue OperationError => e
          raise unless e.code == "OperationNotAllowed" && e.detail.to_s.match?(/\balready (?:been )?generali[sz]ed\b/i)

          save_operation("generalize-copy", { "accepted" => true, "done" => true })
        end

        def create_copy
          ensure_resource(:disk, "creationData" => { "createOption" => "Copy", "sourceResourceId" => resource_id(:snapshot) },
            "osType" => "Linux", "hyperVGeneration" => "V2", "networkAccessPolicy" => "DenyAll", "publicNetworkAccess" => "Disabled")
          ensure_resource(:nsg, "securityRules" => [deny_rule("Inbound"), deny_rule("Outbound")])
          ensure_resource(:vnet, "addressSpace" => { "addressPrefixes" => ["10.190.0.0/24"] },
            "subnets" => [{ "name" => "preparation", "properties" => {
              "addressPrefix" => "10.190.0.0/24", "defaultOutboundAccess" => false,
              "networkSecurityGroup" => { "id" => resource_id(:nsg) }
            } }])
          ensure_resource(:nic, "ipConfigurations" => [{ "name" => "internal", "properties" => {
                            "subnet" => { "id" => "#{resource_id(:vnet)}/subnets/preparation" }, "privateIPAllocationMethod" => "Dynamic"
                          } }])
          ensure_resource(:vm, "hardwareProfile" => { "vmSize" => record.fetch("size") },
            "storageProfile" => {
              "osDisk" => {
                "name" => resource_id(:disk).split("/").last,
                "osType" => "Linux",
                "createOption" => "Attach",
                "managedDisk" => { "id" => resource_id(:disk) },
                "deleteOption" => "Detach",
              },
            },
            "networkProfile" => { "networkInterfaces" => [{ "id" => resource_id(:nic),
                                                            "properties" => { "deleteOption" => "Detach", "primary" => true } }] })
          wait_for("disposable VM agent") do
            view = get("#{resource_id(:vm)}/instanceView")
            Array(view&.dig("vmAgent", "statuses")).any? { |status| status["code"] == "ProvisioningState/succeeded" }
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

        def prepare_guest
          assert_owned!(get(resource_id(:vm)), resource_id(:vm))
          unless record.fetch("operations").key?(command_id)
            body = {
              "location" => record.fetch("location"),
              "properties" => {
                "source" => { "script" => wrapped_script },
                "asyncExecution" => true, "timeoutInSeconds" => [@timeout, 3600].min
              },
            }
            operation(command_id, :put, command_id, body:, api_version: RUN_COMMAND_API)
          end
          wait_for("guest preparation") do
            poll_operation(command_id)
            run = get(command_id, api_version: RUN_COMMAND_API, query: { "$expand" => "instanceView" })
            view = run&.dig("properties", "instanceView") || {}
            execution = view["executionState"]
            observed("guest preparation #{execution}") if execution
            if TERMINAL_STATES.include?(execution) || %w{TimedOut Aborted}.include?(execution) ||
                (execution == "Succeeded" && view["exitCode"] != 0)
              raise Failed, "The preparation script failed on the disposable VM (#{execution}, exit #{view["exitCode"]})"
            end

            execution == "Succeeded" && view["exitCode"] == 0
          end
          save("prepared" => true)
        end

        def wrapped_script
          <<~SCRIPT
            set -eu
            . /etc/os-release
            test "$ID" = ubuntu
            test "$VERSION_ID" = 22.04
            command -v cloud-init >/dev/null
            cloud-init status --wait >/dev/null
            export KITCHEN_EXPORT_BUILD_USER=#{Shellwords.escape(record.fetch("build_user"))}
            printf '%s' '#{Base64.strict_encode64(@script)}' | base64 -d | /bin/bash
            ! getent passwd "$KITCHEN_EXPORT_BUILD_USER" >/dev/null || exit 1
            test ! -e /var/lib/cloud/instance
            if test -s /etc/machine-id; then test "$(cat /etc/machine-id)" = uninitialized; fi
            if find /etc/ssh -maxdepth 1 -name 'ssh_host_*' | grep -q .; then exit 1; fi
            sync
          SCRIPT
        end

        def publish
          save("stage" => "publish")
          version = get(@destination, api_version: GALLERY_API)
          if version
            assert_version!(version)
          elsif !record.fetch("operations").key?("publish")
            validate_destination
            submit_version
          end
          acknowledge_artifact if version || record.dig("operations", "publish", "accepted")
          announce_artifact if record["acknowledged"]

          wait_for("Gallery version provisioning and replication") do
            published = poll_operation("publish")
            current = get(@destination, api_version: GALLERY_API, query: { "$expand" => "ReplicationStatus" })
            if current
              assert_version!(current)
              unless record["acknowledged"]
                acknowledge_artifact
                announce_artifact
              end
              replication_complete?(current) && published
            end
          end
          save("stage" => "cleanup")
        end

        def submit_version
          assert_owned!(get(resource_id(:vm)), resource_id(:vm))
          body = {
            "location" => record.fetch("location"), "tags" => tags,
            "properties" => {
              "storageProfile" => { "source" => { "virtualMachineId" => resource_id(:vm) } },
              "publishingProfile" => {
                "excludeFromLatest" => true,
                "targetRegions" => record.fetch("regions").map { |name| { "name" => name, "regionalReplicaCount" => 1 } },
              },
            }
          }
          operation("publish", :put, @destination, body:, api_version: GALLERY_API,
            headers: { "If-None-Match" => "*" })
        rescue OperationError => e
          if [409, 412].include?(e.status)
            current = get(@destination, api_version: GALLERY_API)
            assert_version!(current) if current
          end

          raise
        end

        def replication_complete?(version)
          properties = version.fetch("properties")
          provisioning = properties["provisioningState"]
          replication = properties.fetch("replicationStatus", {})
          regional = Array(replication["summary"]).to_h { |entry| [normalise_region(entry["region"]), entry["state"]] }
          observed("Gallery provisioning #{provisioning}, replication #{regional.map { |region, state| "#{region}=#{state}" }.join(", ")}")
          if TERMINAL_STATES.include?(provisioning) || ([replication["aggregatedState"]] + regional.values).include?("Failed")
            raise Failed, "Azure reported a failed Gallery version. The Gallery owner can inspect or retire it"
          end

          provisioning == "Succeeded" && replication["aggregatedState"] == "Completed" &&
            record.fetch("regions").all? { |region| regional[region] == "Completed" }
        end

        def acknowledge_artifact
          save("acknowledged" => true)
        end

        def announce_artifact
          @logger.info("Azure Gallery version: #{record.fetch("destination")}")
          @logger.info("az sig image-version show --ids #{Shellwords.escape(record.fetch("destination"))} --expand ReplicationStatus")
        end

        def assert_version!(version)
          reject_collision unless owned?(version) && record.fetch("operations").key?("publish")

          source = version.dig("properties", "storageProfile", "source") || {}
          id = source["virtualMachineId"] || source["id"]
          reject_collision if id && !id.casecmp?(resource_id(:vm))
        end

        def reject_collision
          raise Failed, "Azure Gallery version already exists and belongs to another export: #{@destination}"
        end

        def cleanup
          save("stage" => "cleanup")
          restore_source
          record.fetch("resources").reverse_each do |kind|
            id = resource_id(kind)
            api = resource_api(kind)
            wait_for("cleanup of #{kind}") { remove_resource(kind, id, api) }
          end
        end

        def remove_resource(kind, id, api)
          create = record.dig("operations", id)
          return true unless create
          return false unless poll_operation(id, accept_failure: true)

          current = get(id, api_version: api)
          deletion = "delete-#{kind}"
          if current
            assert_owned!(current, id)
            state = current.dig("properties", "provisioningState")
            return false if %w{Creating Updating}.include?(state)
            return false unless poll_operation(deletion, accept_failure: true)

            operation(deletion, :delete, id, api_version: api, allow_repeat: true, allow: [404])
            false
          else
            # A lost PUT response and a missing GET cannot prove Azure did
            # not accept the resource. Keep it in the recovery journal.
            return false if !record.dig("operations", id, "done") && !record.dig("operations", deletion)

            poll_operation(deletion, accept_failure: true)
          end
        end

        def ensure_resource(kind, properties)
          id = resource_id(kind)
          api = resource_api(kind)
          unless record.dig("operations", id)
            raise Failed, "Azure export resource name collision: #{id}" if get(id, api_version: api)

            save("resources" => record.fetch("resources") | [kind.to_s])
          end
          body = { "location" => record.fetch("location"), "tags" => tags, "properties" => properties }
          operation(id, :put, id, api_version: api, body:, headers: { "If-None-Match" => "*" })
          wait_for("provisioning of #{kind}") do
            ready = poll_operation(id)
            resource = get(id, api_version: api)
            if resource
              assert_owned!(resource, id)
              state = resource.dig("properties", "provisioningState")
              observed("#{kind} #{state}")
              if TERMINAL_STATES.include?(state)
                save_operation(id, { "accepted" => true, "done" => true, "failed" => state })
                raise Failed, "Azure could not provision #{kind}: #{state}"
              end

              if state == "Succeeded" && ready
                save_operation(id, { "accepted" => true, "done" => true }) unless record.dig("operations", id, "done")
                true
              end
            end
          end
        end

        def tags
          { TAG => record.fetch("id") }
        end

        def owned?(resource)
          resource && resource.dig("tags", TAG) == record.fetch("id")
        end

        def assert_owned!(resource, id)
          raise Kitchen::UserError, "Azure export ownership cannot be confirmed for #{id}" unless owned?(resource)
        end

        def resource_id(kind)
          provider, type, suffix = {
            "snapshot" => %w{Compute snapshots snap},
            "disk" => %w{Compute disks os},
            "nsg" => %w{Network networkSecurityGroups nsg},
            "vnet" => %w{Network virtualNetworks net},
            "nic" => %w{Network networkInterfaces nic},
            "vm" => %w{Compute virtualMachines vm},
          }.fetch(kind.to_s)
          "#{@source_group}/providers/Microsoft.#{provider}/#{type}/tkexp-#{record.fetch("id")}-#{suffix}"
        end

        def resource_api(kind)
          case kind.to_s
          when "snapshot", "disk" then DISK_API
          when "nsg", "vnet", "nic" then ArmClient::NETWORK_API_VERSION
          else ArmClient::COMPUTE_API_VERSION
          end
        end

        def command_id
          "#{resource_id(:vm)}/runCommands/#{RUN_COMMAND}"
        end

        def power_action(key, id, action, target)
          current = power_state(get("#{id}/instanceView"))
          existing = record.dig("operations", key)
          return if current == target && (!existing || poll_operation(key))

          operation(key, :post, "#{id}/#{action}", allow_repeat: true,
            query: action == "powerOff" ? { "skipShutdown" => "false" } : {})
          settle_power(key, id, target)
        end

        def settle_power(key, id, target)
          wait_for("#{key} to reach #{target}") do
            done = poll_operation(key)
            power = power_state(get("#{id}/instanceView"))
            observed("#{key} #{power || "unknown"}")
            done && power == target
          end
        end

        def power_state(view)
          Array(view && view["statuses"]).filter_map { |status| status["code"] }.find do |code|
            code.start_with?("PowerState/")
          end&.split("/")&.last
        end

        def operation(key, method, path, allow_repeat: false, **options)
          existing = record.dig("operations", key)
          return if existing && (!allow_repeat || (existing["accepted"] && !existing["failed"]))

          save_operation(key, {})
          response = @client.export_request(method, path, **options)
          headers = response.headers || {}
          url = headers["azure-asyncoperation"] || headers["location"]
          values = { "accepted" => true }
          if url
            values["url"] = @client.export_operation_url(url)
            values["poll_after"] = Time.now.to_i + retry_after(headers)
          elsif response.status != 202
            values["done"] = true
          end
          save_operation(key, values)
        rescue OperationError => e
          if e.status && e.status.between?(400, 499) && ![408, 429].include?(e.status)
            save_operations(record.fetch("operations").reject { |name, _| name == key })
          end
          raise
        end

        def poll_operation(key, accept_failure: false)
          pending = record.dig("operations", key)
          return true unless pending

          if pending["failed"] && !accept_failure
            raise Failed, "Azure export operation failed: #{key} (#{pending["failed"]})"
          end
          return true unless pending["url"] && !pending["done"]
          return false if pending.fetch("poll_after") > Time.now.to_i

          response = @client.export_operation(pending.fetch("url"))
          json = response.json || {}
          state = json["status"] || json.dig("properties", "provisioningState")
          observed("ARM operation #{state || response.status}")
          if TERMINAL_STATES.include?(state)
            save_operation(key, pending.merge("done" => true, "failed" => state))
            raise Failed, "Azure export operation failed: #{key} (#{state})" unless accept_failure

            return true
          end

          complete = state == "Succeeded" || (state.nil? && [200, 201, 204].include?(response.status))
          save_operation(key, pending.merge("done" => complete,
            "poll_after" => Time.now.to_i + retry_after(response.headers || {})))
          complete
        end

        def retry_after(headers)
          value = Integer(headers["retry-after"].to_s, 10, exception: false)
          value && value > 0 ? value : POLL_INTERVAL
        end

        def save_operation(key, value)
          save_operations(record.fetch("operations").merge(key => value))
        end

        def save_operations(operations)
          save("operations" => operations)
        end

        def get(id, **options)
          response = @client.export_request(:get, id, allow: [404], **options)
          response.status == 404 ? nil : response.json
        end

        def wait_for(description)
          loop do
            return if yield

            remaining = @deadline - monotonic
            raise Kitchen::UserError, "Timed out waiting for #{description}" if remaining <= 0

            if monotonic >= @next_progress
              @logger.info("Azure export #{record.fetch("id")}: waiting for #{description}")
              @next_progress = monotonic + 30
            end
            sleep [POLL_INTERVAL, remaining].min
          end
        end

        def observed(state)
          save("observed" => state) unless record["observed"] == state
        end

        def record
          @journal.record
        end

        def save(values)
          @journal.update(values)
        end

        def normalise_region(name)
          name.to_s.downcase.delete(" ")
        end

        def monotonic
          Process.clock_gettime(Process::CLOCK_MONOTONIC)
        end
      end
    end
  end
end

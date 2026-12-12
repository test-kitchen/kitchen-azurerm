require_relative "gallery_policy"

module Kitchen
  module Driver
    module Azure
      # Reserves a private destination and verifies ownership, exclusion and regional replication.
      class GalleryPublication
        VERSION_ID = %r{\A/subscriptions/([\da-f]{8}-(?:[\da-f]{4}-){3}[\da-f]{12})/resourceGroups/([\w.()-]+)/providers/Microsoft\.Compute/galleries/[\w.-]+/images/[\w.-]+/versions/(\d+\.\d+\.\d+)\z}i
        GALLERY_API = "2024-03-03".freeze
        SHARING_QUERY = { "$select" => "Permissions" }.freeze

        extend Forwardable
        def_delegators :@session, :get, :record, :save, :observed, :wait_for

        attr_reader :destination, :destination_group

        def self.version_match(id)
          return if id.to_s.split("/").intersect?(%w{. ..})

          match = VERSION_ID.match(id.to_s)
          match if match && match[3].split(".").all? { |n| n.to_i <= 2_147_483_647 && n.to_i.to_s == n }
        end

        def initialize(session, destination, source_group)
          @session = session
          @operations = session.operations
          @logger = session.logger
          @destination = destination.to_s
          unless self.class.version_match(@destination)
            raise Kitchen::UserError, "Set export_gallery_version_id to a full Azure Compute Gallery version ID (major.minor.patch)"
          end

          @definition = @destination.sub(%r{/versions/[^/]+\z}i, "")
          @gallery = @definition.sub(%r{/images/[^/]+\z}i, "")
          @destination_group = @gallery.split(%r{/providers/}i, 2).first
          if source_group.casecmp?(@destination_group)
            raise Kitchen::UserError, "The export gallery must be outside the source resource group"
          end
        end

        def check_private
          gallery = get(@gallery, api_version: GALLERY_API, query: SHARING_QUERY)
          unless GalleryPolicy.permission(gallery) == "Private"
            raise Kitchen::UserError, "Confirm private Gallery sharing (Azure RBAC only) before exporting"
          end
        end

        def validate_destination(available: true)
          definition = get(@definition, api_version: GALLERY_API)&.fetch("properties", {}) || {}
          check_private

          features = Array(definition["features"])
          security = features.find { |feature| feature["name"].casecmp?("SecurityType") }
          incompatible = features.any? { |feature| !feature["name"].casecmp?("SecurityType") }
          unless definition.values_at("osType", "osState", "hyperVGeneration") == %w{Linux Generalized V2} &&
              ["", "x64"].include?(definition["architecture"].to_s.downcase) && definition["purchasePlan"].nil? &&
              !incompatible && (security.nil? || %w{none standard}.include?(security["value"].to_s.downcase))
            raise Kitchen::UserError, "The Gallery image definition must be Generalized Linux x64 Gen2 with Standard security"
          end

          reject_collision if available && get(@destination, api_version: GALLERY_API)
        end

        def confirm_completed(resources)
          @resources = resources
          validate_destination(available: false)
          current = version_with_replication
          raise Kitchen::UserError, "The recorded Gallery version is missing. Choose a fresh version" unless current

          assert_version!(current)
          unless replication_complete?(current)
            raise Kitchen::UserError, "The recorded Gallery version is no longer ready"
          end

          announce_artifact
        end

        def publish(resources)
          @resources = resources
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
            published = @operations.poll("publish")
            current = version_with_replication
            if current
              assert_version!(current)
              unless record["acknowledged"]
                acknowledge_artifact
                announce_artifact
              end
              replication_complete?(current) && published
            end
          end
          check_private
          save("stage" => "cleanup")
        end

        private

        def version_with_replication
          get(@destination, api_version: GALLERY_API, query: { "$expand" => "ReplicationStatus" })
        end

        def submit_version
          @resources.assert_owned_vm!
          body = {
            "location" => record.fetch("location"), "tags" => @resources.tags,
            "properties" => {
              "storageProfile" => { "source" => { "virtualMachineId" => @resources.id(:vm) } },
              "publishingProfile" => {
                "excludeFromLatest" => true,
                "targetRegions" => record.fetch("regions").map { |name| { "name" => name, "regionalReplicaCount" => 1 } },
              },
            }
          }
          @operations.submit("publish", :put, @destination, body:, api_version: GALLERY_API,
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
          summary = record.fetch("regions").map do |region|
            state = regional[region]
            "#{region}=#{%w{Unknown Replicating Completed Failed}.include?(state) ? state : "unknown"}"
          end
          observed("Gallery replication #{summary.join(", ")}")
          if ExportSession::TERMINAL_STATES.include?(provisioning) || ([replication["aggregatedState"]] + regional.values).include?("Failed")
            raise ExportFailed, "Azure reported a failed Gallery version. The Gallery owner can inspect or retire it"
          end

          profile = properties.fetch("publishingProfile", {})
          if provisioning == "Succeeded" && !GalleryPolicy.excluded?(profile)
            raise Kitchen::UserError, "Azure has not confirmed exclusion from latest. Check the Gallery version before retrying"
          end

          targets = Array(profile["targetRegions"]).map { |target| normalise_region(target["name"]) }
          provisioning == "Succeeded" && replication["aggregatedState"] == "Completed" &&
            record.fetch("regions").all? { |region| targets.include?(region) && regional[region] == "Completed" }
        end

        def acknowledge_artifact
          save("acknowledged" => true)
        end

        def announce_artifact
          @logger.info("Azure Gallery version: #{record.fetch("destination")}")
          @logger.info("az sig image-version show --ids #{Shellwords.escape(record.fetch("destination"))} --expand ReplicationStatus")
        end

        def assert_version!(version)
          reject_collision unless @resources.owned?(version) && record.fetch("operations").key?("publish")

          source = version.dig("properties", "storageProfile", "source") || {}
          source.values_at("virtualMachineId", "id").compact.each do |id|
            reject_collision unless id.to_s.casecmp?(@resources.id(:vm))
          end
        end

        def reject_collision
          raise ExportFailed, "Azure Gallery version already exists and belongs to another export: #{@destination}"
        end

        def normalise_region(name)
          name.to_s.downcase.delete(" ")
        end
      end
    end
  end
end

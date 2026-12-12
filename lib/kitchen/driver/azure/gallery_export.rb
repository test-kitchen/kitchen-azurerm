require "forwardable" unless defined?(Forwardable)
require "securerandom" unless defined?(SecureRandom)

require_relative "export_journal"
require_relative "export_identity"
require_relative "export_session"
require_relative "export_resources"
require_relative "export_permissions"
require_relative "source_capture"
require_relative "guest_preparation"
require_relative "gallery_publication"

module Kitchen
  module Driver
    module Azure
      # Coordinates one recoverable export to a private Gallery version.
      class GalleryExport
        # @param client [ArmClient]
        # @param source_id [String]
        # @param identity [ExportIdentity]
        # @param config [Hash]
        # @param logger [Logger]
        # @param restore_connection [Proc] checks the original guest after restart.
        def initialize(client:, source_id:, identity:, config:, logger:, restore_connection:)
          @client = client
          @identity = identity
          @source_id = source_id
          @config = config
          @logger = logger
          @restore_connection = restore_connection
        end

        def self.validate_source_id!(id)
          unless id.match?(%r{\A/subscriptions/[\da-f-]{36}/resourceGroups/[\w.()-]+/providers/Microsoft\.Compute/virtualMachines/[\w.-]+\z}i) &&
              !id.split("/").intersect?(%w{. ..})
            raise Kitchen::UserError, "Invalid Azure VM resource ID in Kitchen state"
          end
        end

        def run
          self.class.validate_source_id!(@source_id)

          timeout = Integer(@config.fetch(:export_timeout).to_s, 10, exception: false)
          raise Kitchen::UserError, "export_timeout must be a positive number of seconds" unless timeout && timeout > 0

          @journal = ExportJournal.new(@config.fetch(:export_journal_directory), @client.environment.resource_manager_url.downcase)
          @session = ExportSession.new(@client, @journal, @logger, timeout)
          @guest = GuestPreparation.new(@session, @config)
          @journal.synchronize(@source_id, @config[:export_gallery_version_id].to_s) { run_attempt }
        end

        private

        def bind_resources
          # Lock keys ignore case, but operation keys must keep their original spelling.
          source = record&.dig("source") || @source_id
          destination = record&.fetch("destination") || @config[:export_gallery_version_id]
          @source_group = source.split(%r{/providers/}i, 2).first
          @publication = GalleryPublication.new(@session, destination, @source_group)
          @source = SourceCapture.new(@session, source, @restore_connection)
        end

        def begin_attempt
          digest = @guest.script_digest
          source = @source.inspect_source
          @identity.check!(source)
          @publication.validate_destination
          ExportPermissions.new(@client).check(@source_group, @publication.destination_group)
          @journal.start(source.merge(
            "identity" => @identity.evidence,
            "id" => SecureRandom.hex(12), "destination" => @publication.destination, "source" => @source_id,
            "regions" => requested_regions(source.fetch("location")), "script_digest" => digest,
            "stage" => "capture", "operations" => {}, "resources" => []
          ))
          @logger.info("Azure export #{record.fetch("id")} recorded for #{@source_id}")
        end

        def run_attempt
          bind_resources
          if record && record["identity"] && record.dig("identity", "mode") != @identity.evidence.fetch("mode")
            raise Kitchen::UserError, "Resume with the original export command. Package and verified publication require separate versions"
          end

          existing = !!record
          begin_attempt unless existing
          resources = ExportResources.new(@session, @source_group)
          return completed_result(resources) if record["complete"]

          resume_export(resources, existing) unless record["failure"] || record["stage"] == "cleanup"
          @journal.update("stage" => "cleanup")
          @source.restore_source
          resources.cleanup
          @journal.update("complete" => true)
          completed_result(resources)
        rescue ::StandardError => e
          raise Kitchen::UserError, failure_message(e), cause: nil
        end

        def completed_result(resources)
          raise Kitchen::UserError, record["failure"] if record["failure"]

          unless record["identity"] == @identity.evidence && @guest.proven?(resources) && record["prepared"] && record["generalized"]
            raise Kitchen::UserError, "Cannot confirm the original export session and guest preparation. Inspect the version and choose a new one"
          end

          @identity.check!(record)
          @source.assert_ready
          @publication.confirm_completed(resources)
          @logger.info("Azure export #{record.fetch("id")} ready for handoff")
          record.fetch("destination")
        end

        def resume_export(resources, existing)
          unless record["identity"] == @identity.evidence
            # Never make a fresh submission with obsolete evidence. Reconcile
            # any in-flight PUT before removing resources it might still need.
            if record.fetch("operations").key?("publish")
              @publication.publish(resources)
              return
            end
            raise ExportFailed, SourceCapture::UNSAFE_CAPTURE if record.dig("operations", "start-source") && !record["snapshot_ready"]

            raise ExportFailed, "The original export session cannot be verified. Use a new Gallery version"
          end

          @identity.check!(record)
          if existing && record["stage"] == "capture" && !record["snapshot_ready"] && !record.fetch("operations").key?("stop-source")
            ExportPermissions.new(@client).check(@source_group, @publication.destination_group)
          end
          @source.capture_disk(resources)
          @source.assert_ready
          @guest.prepare_copy(resources) unless record.fetch("operations").key?("publish")
          @source.assert_ready
          @publication.publish(resources)
        rescue ExportFailed => e
          @journal.update("failure" => e.message)
        end

        def failure_message(error)
          message = ExportSession.error_summary(error)
          return message unless record

          detail = "Azure export #{record.fetch("id")} at #{record.fetch("stage")}. " \
            "Last observed Azure state: #{record["observed"] || "none"}. #{message}"
          detail += " Version: #{record.fetch("destination")}." if record["acknowledged"]
          detail += " Source restoration is pending." if record["restore"]
          detail += " Resume the same export with the retained source and version." unless record["complete"]
          @logger.error(detail)
          detail
        end

        def requested_regions(location)
          configured = @config[:export_replication_regions]
          if configured && (!configured.is_a?(Array) || configured.empty? ||
            configured.any? { |region| !region.is_a?(String) || !region.match?(/\A[a-z0-9]+\z/i) })
            raise Kitchen::UserError, "export_replication_regions must be a list of Azure region names such as eastus"
          end

          ([location.downcase.delete(" ")] + Array(configured).map(&:downcase)).uniq
        end

        def record
          @journal.record
        end
      end
    end
  end
end

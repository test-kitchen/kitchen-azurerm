require_relative "gallery_export"
require_relative "source_connection"

module Kitchen
  module Driver
    module Azure
      # Driver entry points for Core publication, legacy packaging and read-only status.
      module ImagePublishing
        # Publishes an existing instance as a private Gallery image version.
        #
        # @param state [Hash] persisted state of the instance to export.
        # @return [String] the exact Gallery version ARM ID.
        def package(state)
          export_image(state, ExportIdentity.new(state))
        end

        # Core owns verification and the publication lock. A snapshot export
        # still uses the independent package command on older Core versions.
        def publish(state)
          if state[:publication_cleanup_pending]
            raise Kitchen::UserError, "Already published. Run kitchen destroy to finish cleanup"
          end
          unless state[:last_action] == "verify" && state[:last_error].nil? && !state[:verification_in_progress] &&
              %i{instance_session_id last_action_id}.all? { |key| state[key].is_a?(String) && !state[key].strip.empty? }
            raise Kitchen::UserError, "Run kitchen verify successfully before publishing"
          end

          export_image(state, ExportIdentity.new(state, verification: state.fetch(:last_action_id)))
        end

        # Reads an exact Gallery version independently of the source VM state.
        #
        # @param image_id [String] the full Gallery version ARM resource ID.
        # @return [Hash] artifact, scan and findings for the Core release report.
        def release_status(image_id)
          require_relative "gallery_release_status"

          version = GalleryPublication.version_match(image_id)
          raise Kitchen::UserError, "Enter a full Azure Compute Gallery version resource ID" unless version

          client = AzureCredentials.new(subscription_id: version[1], environment: config[:azure_environment]).arm_client
          GalleryReleaseStatus.new(client).report(image_id)
        end

        private

        # A resource group and VM name may have been reused between publish
        # and destroy. Check the saved scope before any fallback or orphan path.
        def publication_cleanup_client(state)
          if config[:explicit_resource_group_name] && config[:destroy_explicit_resource_group] == false &&
              config[:destroy_resource_group_contents] != true
            raise Kitchen::UserError, "Source retained by explicit resource group policy. Kitchen state kept. Resolve retention before cleanup"
          end

          required = %i{server_id subscription_id azure_environment azure_resource_group_name vm_name
                        azure_vm_id azure_os_disk_id instance_session_id}
          unless required.all? { |key| state[key].is_a?(String) && !state[key].strip.empty? }
            raise Kitchen::UserError, "Incomplete saved Azure source identity. Publication cleanup stopped"
          end

          source = virtual_machine_id(state[:subscription_id], state[:azure_resource_group_name], state[:vm_name])
          GalleryExport.validate_source_id!(source)
          client = status_arm_client(state)
          ExportIdentity.new(state).check!(ExportIdentity.read!(client, source))
          client
        rescue OperationError, TransientError
          raise Kitchen::UserError, "Could not confirm the original Azure source. Publication cleanup stopped", cause: nil
        end

        def export_image(state, identity)
          source = %i{subscription_id azure_environment azure_resource_group_name vm_name}.to_h do |key|
            value = state[key]
            raise Kitchen::UserError, "Azure export requires persisted VM state (missing #{key})" if value.to_s.empty?

            [key, value]
          end
          client = status_arm_client(state)
          GalleryExport.new(
            client: client,
            identity: identity,
            source_id: virtual_machine_id(source[:subscription_id], source[:azure_resource_group_name], source[:vm_name]),
            config: config,
            logger: logger,
            restore_connection: SourceConnection.new(client, instance, state, config)
          ).run
        end
      end
    end
  end
end

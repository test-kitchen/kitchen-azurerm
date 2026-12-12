# frozen_string_literal: true

module Kitchen
  module Driver
    module Azure
      # Reads current Gallery metadata without starting an export or a scan.
      class GalleryReleaseStatus
        VISIBILITY = {
          "Private" => "private (Azure RBAC)",
          "Groups" => "direct shared",
          "Community" => "community",
        }.freeze

        def initialize(client)
          @client = client
        end

        # @return [Hash] artifact status and the availability of scan evidence.
        def report(image_id)
          response = @client.export_request(:get, image_id,
            api_version: GalleryPublication::GALLERY_API, query: { "$expand" => "ReplicationStatus" }, allow: [404])
          raise Kitchen::UserError, "Gallery version is missing or unavailable: #{image_id}" if response.status == 404

          version = response.json
          unless version.is_a?(Hash) && version["properties"].is_a?(Hash) &&
              version.fetch("id", image_id).to_s.casecmp?(image_id)
            raise Kitchen::UserError, "Azure returned an invalid Gallery version response for #{image_id}"
          end

          properties = version.fetch("properties")
          publishing = properties.fetch("publishingProfile", {})
          replication = properties.fetch("replicationStatus", {})
          regional = Array(replication["summary"]).to_h { |region| region.values_at("region", "state") }
          exclusion = GalleryPolicy.excluded?(publishing)
          {
            artifact: {
              id: image_id,
              type: "Azure Compute Gallery version",
              location: version["location"],
              status: status(properties, replication, regional, exclusion),
              provisioning_status: properties["provisioningState"],
              replication_status: replication["aggregatedState"],
              target_regions: Array(publishing["targetRegions"]).map { |target| target["name"] },
              regional_replication: regional,
              excluded_from_latest: exclusion,
              **sharing(image_id),
            },
            scan: { status: "unknown" },
            findings: nil,
          }
        rescue OperationError, TransientError => e
          raise Kitchen::UserError, "Could not read Gallery version #{image_id}. #{ExportSession.error_summary(e)}", cause: nil
        rescue TypeError, NoMethodError, KeyError
          raise Kitchen::UserError, "Invalid Gallery version metadata for #{image_id}", cause: nil
        end

        private

        def status(properties, replication, regional, exclusion)
          details = [properties["provisioningState"]]
          details << "replication #{replication["aggregatedState"]}" if replication["aggregatedState"]
          regional.each { |name, state| details << "#{name}=#{state || "unknown"}" }
          details << { true => "excluded from latest", false => "included in latest" }.fetch(exclusion, "latest exclusion unknown")
          details.compact.join(", ")
        end

        def sharing(image_id)
          gallery_id = image_id.sub(%r{/images/[^/]+/versions/[^/]+\z}i, "")
          response = @client.export_request(:get, gallery_id, api_version: GalleryPublication::GALLERY_API,
            query: GalleryPublication::SHARING_QUERY, allow: [403, 404])
          case response.status
          when 403 then return { visibility: "unknown", sharing_error: "Gallery read denied" }
          when 404 then return { visibility: "unknown", sharing_error: "Gallery unavailable" }
          end

          gallery = response.json
          unless gallery.is_a?(Hash) && gallery.fetch("id", gallery_id).to_s.casecmp?(gallery_id)
            return { visibility: "unknown", sharing_error: "Invalid Gallery response" }
          end

          permission = GalleryPolicy.permission(gallery)
          return { visibility: "unknown", sharing_error: "Gallery sharing permission unavailable" } unless VISIBILITY.key?(permission)

          { visibility: VISIBILITY.fetch(permission) }
        rescue OperationError => e
          reason = e.status ? " (HTTP #{e.status})" : ""
          { visibility: "unknown", sharing_error: "Gallery read unavailable#{reason}" }
        rescue TransientError
          { visibility: "unknown", sharing_error: "Gallery connection unavailable" }
        rescue TypeError
          { visibility: "unknown", sharing_error: "Invalid Gallery response" }
        end
      end
    end
  end
end

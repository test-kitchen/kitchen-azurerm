RSpec.describe Kitchen::Driver::Azurerm, "#release_status" do
  subject(:driver) { build_driver }

  let(:subscription) { "11aaaaaa-b0d3-4ed9-94db-f73733be6f3c" }
  let(:gallery) { "/subscriptions/#{subscription}/resourceGroups/images/providers/Microsoft.Compute/galleries/private" }
  let(:version) { "#{gallery}/images/ubuntu/versions/1.2.3" }
  let(:client) { instance_double(Kitchen::Driver::Azure::ArmClient) }
  let(:credentials) { instance_double(Kitchen::Driver::AzureCredentials, arm_client: client) }
  let(:api_version) { Kitchen::Driver::Azure::GalleryPublication::GALLERY_API }
  let(:version_query) { { "$expand" => "ReplicationStatus" } }

  def response(status, json = nil)
    Kitchen::Driver::Azure::Http::Response.new(status, json&.to_json, {})
  end

  it "rejects non-version IDs before resolving credentials" do
    expect(Kitchen::Driver::AzureCredentials).not_to receive(:new)
    expect { driver.release_status("#{gallery}/images/ubuntu/versions/latest") }
      .to raise_error(Kitchen::UserError, /full Azure Compute Gallery version/)
  end

  context "with a version ID" do
    before do
      expect(Kitchen::Driver::AzureCredentials).to receive(:new)
        .with(subscription_id: subscription, environment: "Azure").at_least(:once).and_return(credentials)
    end

    it "reports live replication, visibility and unknown scan evidence" do
      expect(client).to receive(:export_request)
        .with(:get, version, api_version:, query: version_query, allow: [404])
        .and_return(response(200, {
          "id" => version,
          "location" => "eastus",
          "properties" => {
            "provisioningState" => "Succeeded",
            "publishingProfile" => { "excludeFromLatest" => true, "targetRegions" => [{ "name" => "eastus" }] },
            "replicationStatus" => {
              "aggregatedState" => "InProgress",
              "summary" => [{ "region" => "eastus", "state" => "Replicating" }],
            },
          },
        }))
      expect(client).to receive(:export_request).with(:get, gallery, api_version:, query: { "$select" => "Permissions" }, allow: [403, 404])
        .and_return(response(200, { "properties" => { "sharingProfile" => { "permissions" => "Private" } } }))

      report = driver.release_status(version)
      expect(report[:artifact]).to include(
        id: version, visibility: "private (Azure RBAC)",
        replication_status: "InProgress", regional_replication: { "eastus" => "Replicating" },
        excluded_from_latest: true
      )
      expect(report).to include(scan: { status: "unknown" }, findings: nil)
    end

    it "reports regional inclusion and contradictory sharing evidence" do
      publishing = { "excludeFromLatest" => true, "targetRegions" => [{ "name" => "eastus", "excludeFromLatest" => false }] }
      sharing = { "permissions" => "Private", "communityGalleryInfo" => { "communityGalleryEnabled" => true } }
      allow(client).to receive(:export_request).with(:get, version, any_args)
        .and_return(response(200, { "id" => version, "properties" => { "publishingProfile" => publishing } }))
      allow(client).to receive(:export_request).with(:get, gallery, any_args)
        .and_return(response(200, { "properties" => { "sharingProfile" => sharing } }))
      result = driver.release_status(version).fetch(:artifact)
      expect(result).to include(excluded_from_latest: false, visibility: "unknown")
      expect(result[:status]).to include("included in latest")
    end

    it "reports exclusion when every target overrides a global inclusion" do
      targets = [{ "name" => "eastus", "excludeFromLatest" => true }, { "name" => "westus", "regionalExcludeFromLatest" => true }]
      publishing = { "excludeFromLatest" => false, "targetRegions" => targets }
      allow(client).to receive(:export_request).with(:get, version, any_args) do
        response(200, { "id" => version, "properties" => { "publishingProfile" => publishing } })
      end
      allow(client).to receive(:export_request).with(:get, gallery, any_args).and_return(response(403))
      result = driver.release_status(version).fetch(:artifact)
      expect(result).to include(excluded_from_latest: true)
      expect(result[:status]).to include("excluded from latest")

      targets.last.delete("regionalExcludeFromLatest")
      expect(driver.release_status(version).fetch(:artifact)).to include(excluded_from_latest: false)
    end

    it "keeps the artifact report when reading the parent gallery is forbidden" do
      allow(client).to receive(:export_request).with(:get, version, api_version:, query: version_query, allow: [404])
        .and_return(response(200, { "id" => version, "properties" => {} }))
      allow(client).to receive(:export_request).with(:get, gallery, api_version:, query: { "$select" => "Permissions" }, allow: [403, 404])
        .and_return(response(403))

      expect(driver.release_status(version)[:artifact]).to include(visibility: "unknown", sharing_error: "Gallery read denied")
    end

    it "keeps provisioning evidence without assuming missing permissions are private" do
      allow(client).to receive(:export_request).with(:get, version, api_version:, query: version_query, allow: [404])
        .and_return(response(200, { "id" => version, "properties" => { "provisioningState" => "Succeeded" } }))
      allow(client).to receive(:export_request).with(:get, gallery, api_version:, query: { "$select" => "Permissions" }, allow: [403, 404])
        .and_return(response(200, { "properties" => {} }), response(200, { "properties" => "invalid" }))
      expect(driver.release_status(version)[:artifact]).to include(
        visibility: "unknown", provisioning_status: "Succeeded", excluded_from_latest: nil
      )
      expect(driver.release_status(version)[:artifact]).to include(sharing_error: "Invalid Gallery response")
    end

    it "rejects metadata from a different version" do
      expect(client).to receive(:export_request).with(:get, version, api_version:, query: version_query, allow: [404])
        .and_return(response(200, { "id" => "#{version}0", "properties" => {} }))
      expect { driver.release_status(version) }.to raise_error(Kitchen::UserError, /invalid Gallery version/)
    end

    it "withholds raw client errors from status output" do
      expect(client).to receive(:export_request).with(:get, version, api_version:, query: version_query, allow: [404])
        .and_raise(Kitchen::Driver::Azure::OperationError.new("private-token", status: 401))
      expect { driver.release_status(version) }.to raise_error(Kitchen::UserError, /HTTP 401/) { |error|
        expect(error.message).not_to include("private-token")
        expect(error.cause).to be_nil
      }
    end

    it "reports an unavailable version without reading the parent gallery" do
      expect(client).to receive(:export_request).with(:get, version, api_version:, query: version_query, allow: [404])
        .and_return(response(404))
      expect { driver.release_status(version) }.to raise_error(Kitchen::UserError, /version is missing or unavailable/)
    end
  end
end

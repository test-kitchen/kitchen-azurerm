require "spec_helper"
require "kitchen/cli"

RSpec.describe "kitchen publish status with the AzureRM driver" do
  let(:gallery) do
    "/subscriptions/00000000-1111-2222-3333-444444444444/resourceGroups/images/providers/Microsoft.Compute/galleries/private"
  end
  let(:version) { "#{gallery}/images/jammy/versions/1.2.3" }
  let(:arm) { "https://management.usgovcloudapi.net" }

  around do |example|
    Dir.mktmpdir("azure-release-status") do |directory|
      Dir.chdir(directory) do
        File.write("kitchen.yml", <<~YAML)
          driver:
            name: azurerm
            azure_environment: AzureUSGovernment
            subscription_id: 11111111-2222-3333-4444-555555555555
          provisioner:
            name: shell
          platforms:
            - name: jammy
          suites:
            - name: default
        YAML
        example.run
      end
    end
  end

  before do
    skip "Core does not expose publish status" unless Kitchen::CLI.method_defined?(:inspect_published_artifact)

    set_env("AZURE_TENANT_ID" => "tenant", "AZURE_CLIENT_ID" => "client", "AZURE_CLIENT_SECRET" => "secret")
    stub_request(:post, "https://login.microsoftonline.us/tenant/oauth2/token")
      .to_return(body: '{"access_token":"token","expires_in":"3600"}')
  end

  it "keeps replication and unknown scan evidence when Azure cannot read the parent Gallery" do
    artifact = stub_request(:get, "#{arm}#{version}")
      .with(query: { "api-version" => "2024-03-03", "$expand" => "ReplicationStatus" },
        headers: { "Authorization" => "Bearer token" })
      .to_return(body: JSON.generate({
        "id" => version,
        "location" => "usgovvirginia",
        "properties" => {
          "provisioningState" => "Succeeded",
          "publishingProfile" => { "excludeFromLatest" => true },
          "replicationStatus" => {
            "aggregatedState" => "InProgress",
            "summary" => [{ "region" => "US Gov Virginia", "state" => "Replicating" }],
          },
        },
      }))
    parent = stub_request(:get, "#{arm}#{gallery}").with(query: { "api-version" => "2024-03-03", "$select" => "Permissions" })
      .to_return(status: 503)

    command = ["publish", "status", "default-jammy", "--artifact-id=#{version}", "--json"]
    expect { Kitchen::CLI.start(command) }.to output(satisfy { |output|
      report = JSON.parse(output)
      expect(report.fetch("artifact")).to include(
        "id" => version, "provisioning_status" => "Succeeded", "replication_status" => "InProgress",
        "regional_replication" => { "US Gov Virginia" => "Replicating" }, "excluded_from_latest" => true,
        "visibility" => "unknown", "sharing_error" => "Gallery read unavailable (HTTP 503)"
      )
      expect(report).to include("scan" => { "status" => "unknown" }, "findings" => nil)
      true
    }).to_stdout

    expect { Kitchen::CLI.start(command.take(4)) }.to output(/US Gov Virginia=Replicating/).to_stdout
    expect(artifact).to have_been_requested.twice
    expect(parent).to have_been_requested.twice
  end
end

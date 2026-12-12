# Exercises the whole stack - driver, credentials, token provider, ARM client,
# HTTP - with nothing doubled below the driver itself. Only the wire is stubbed.
#
# The per-layer specs verify each piece in isolation; this one catches wiring
# mistakes between them, which is exactly the class of bug that appears when
# swapping out an SDK.
RSpec.describe Kitchen::Driver::Azurerm, "over HTTP" do
  subject(:driver) { build_driver(subscription_id:, location: "eastus2") }

  let(:subscription_id) { "115b12cb-b0d3-4ed9-94db-f73733be6f3c" }
  let(:arm) { "https://management.azure.com/subscriptions/#{subscription_id}" }
  let(:state) { {} }
  let(:resource_group) { %r{#{Regexp.escape(arm)}/resourcegroups/[^/?]+\?} }

  before do
    set_env(
      "AZURE_TENANT_ID" => "a-tenant",
      "AZURE_CLIENT_ID" => "a-client",
      "AZURE_CLIENT_SECRET" => "a-secret"
    )

    stub_request(:post, "https://login.microsoftonline.com/a-tenant/oauth2/token")
      .to_return(status: 200, body: '{"access_token":"a-token","expires_in":"3599"}')

    stub_request(:put, resource_group).to_return(status: 200, body: "{}")
    stub_request(:put, %r{/deployments/deploy-}).to_return(status: 201, body: "{}")
    stub_request(:get, %r{/deployments/deploy-[^/]+\?}).to_return(
      status: 200, body: '{"properties":{"provisioningState":"Succeeded"}}'
    )
    stub_request(:get, %r{/deployments/.+/operations}).to_return(status: 200, body: '{"value":[]}')
    stub_request(:get, %r{/publicIPAddresses/publicip}).to_return(
      status: 200,
      body: '{"properties":{"ipAddress":"40.121.0.1","dnsSettings":{"fqdn":"kitchen.eastus2.cloudapp.azure.com"}}}'
    )
  end

  it "creates the instance and resolves its address" do
    driver.create(state)
    expect(state[:hostname]).to eq("40.121.0.1")
  end

  it "acquires a token once and reuses it across every ARM call" do
    driver.create(state)
    expect(a_request(:post, "https://login.microsoftonline.com/a-tenant/oauth2/token")).to have_been_made.once
  end

  it "authenticates every ARM call with that token" do
    driver.create(state)
    expect(a_request(:put, resource_group).with(headers: { "Authorization" => "Bearer a-token" }))
      .to have_been_made
  end

  it "sends a deployment whose template is valid ARM JSON" do
    driver.create(state)
    expect(a_request(:put, %r{/deployments/deploy-}).with { |request|
      expect(request.body).to be_a_valid_arm_template_deployment
      true
    }).to have_been_made
  end

  it "polls the deployment until it reports a terminal state" do
    driver.create(state)
    expect(a_request(:get, %r{/deployments/deploy-[^/]+\?})).to have_been_made
  end

  it "surfaces an Azure error rather than a transport exception" do
    stub_request(:put, resource_group).to_return(
      status: 403,
      body: '{"error":{"code":"AuthorizationFailed","message":"nope"}}'
    )

    expect { driver.create(state) }.to raise_error(Kitchen::Driver::Azure::OperationError, /HTTP 403/)
  end

  it "retries a transient network failure" do
    stub_request(:put, resource_group)
      .to_raise(Errno::ECONNRESET).then
      .to_return(status: 200, body: "{}")

    expect { driver.create(state) }.not_to raise_error
    expect(a_request(:put, resource_group)).to have_been_made.twice
  end

  it "launches an exact Gallery version with a fresh OS profile" do
    version_id = "/subscriptions/#{subscription_id}/resourceGroups/images/providers/Microsoft.Compute/galleries/private/images/jammy/versions/1.2.3"
    driver = build_driver(subscription_id:, location: "eastus2", image_id: version_id, username: "fresh")
    driver.create(state)

    expect(a_request(:put, %r{/deployments/deploy-}).with { |request|
      properties = JSON.parse(request.body).fetch("properties")
      vm = vm_resource(properties.fetch("template")).fetch("properties")
      expect(properties.dig("parameters", "imageId", "value")).to eq(version_id)
      expect(vm.dig("storageProfile", "imageReference", "id")).to eq("[parameters('imageId')]")
      expect(vm.dig("osProfile", "adminUsername")).to eq("[parameters('adminUsername')]")
      expect(properties.dig("parameters", "adminUsername", "value")).to eq("fresh")
      true
    }).to have_been_made
  end

  it "captures mutation response headers and authenticates only same-cloud polling links" do
    client = Kitchen::Driver::AzureCredentials.new(subscription_id:, environment: "Azure").arm_client
    id = "/subscriptions/#{subscription_id}/resourceGroups/images/providers/Microsoft.Compute/galleries/private/images/jammy/versions/1.2.3"
    status = "#{arm}/providers/Microsoft.Compute/locations/eastus2/operations/example?api-version=2024-03-03"
    submit = stub_request(:put, "https://management.azure.com#{id}?api-version=2024-03-03")
      .with(headers: { "If-None-Match" => "*" }, body: '{"location":"eastus2"}')
      .to_return(status: 202, headers: { "Azure-AsyncOperation" => status, "Retry-After" => "7" })
    poll = stub_request(:get, status).with(headers: { "Authorization" => "Bearer a-token" })
      .to_return(status: 200, body: '{"status":"Succeeded"}')

    response = client.export_request(:put, id, api_version: "2024-03-03",
      body: { "location" => "eastus2" }, headers: { "If-None-Match" => "*" })
    expect(response.headers).to include("azure-asyncoperation" => status, "retry-after" => "7")
    expect(client.export_operation(status).json).to eq("status" => "Succeeded")
    expect { client.export_operation("https://outside.invalid/operations/example") }
      .to raise_error(Kitchen::Driver::Azure::OperationError, /unexpected export operation URL/)
    expect(submit).to have_been_requested.once
    expect(poll).to have_been_requested.once
  end

  it "rejects unexpected operation URLs before authorisation without exposing their query strings" do
    client = Kitchen::Driver::AzureCredentials.new(subscription_id:, environment: "Azure").arm_client
    expect(client.token_provider).not_to receive(:authorization_header)
    ["http://management.azure.com/status", "https://user@management.azure.com/status",
     "https://management.azure.com:8443/status", "https://management.azure.com/path?sig=private-token",
     "https://management.azure.com/path#private-token", "https://management.azure.com/invalid path"].each do |url|
       expect { client.export_operation(url) }.to raise_error(Kitchen::Driver::Azure::OperationError) { |error|
         expect(error.message).not_to include("private-token")
       }
     end
  end

  describe "#destroy" do
    let(:state) do
      { uuid: "abc123", server_id: "vmabc123", azure_resource_group_name: "kitchen-rg",
        subscription_id:, azure_environment: "Azure" }
    end

    it "deletes the resource group" do
      stub = stub_request(:delete, "#{arm}/resourcegroups/kitchen-rg").with(query: hash_including({}))
        .to_return(status: 202)

      driver.destroy(state)
      expect(stub).to have_been_requested
    end
  end

  # Asserts the body of a deployment request carries a parseable ARM template.
  matcher :be_a_valid_arm_template_deployment do
    match do |body|
      template = JSON.parse(body).dig("properties", "template")
      template.is_a?(Hash) && template["resources"].is_a?(Array)
    end
  end

  it "records the unique VM and managed OS disk at creation for export" do
    driver = build_driver(subscription_id:, location: "eastus2", export_gallery_version_id: "configured")
    disk = "#{arm}/resourceGroups/build/providers/Microsoft.Compute/disks/source-os".delete_prefix("https://management.azure.com")
    stub_request(:get, %r{/virtualMachines/[^/?]+\?}).to_return do |request|
      properties = { "vmId" => "original-vm", "storageProfile" => { "osDisk" => { "managedDisk" => { "id" => disk } } } }
      { status: 200, body: JSON.generate({ "id" => request.uri.path, "properties" => properties }) }
    end
    driver.create(state)
    expect(state).to include(azure_vm_id: "original-vm", azure_os_disk_id: disk)
  end

  it "separates cached status clients by persisted cloud and subscription" do
    saved = { subscription_id: subscription_id, azure_environment: "Azure" }
    public_client = driver.status_arm_client(saved)
    expect(driver.status_arm_client(saved)).to equal(public_client)
    government = driver.status_arm_client(saved.merge(azure_environment: "AzureUSGovernment"))
    expect(government.environment.resource_manager_url).to eq("https://management.usgovcloudapi.net")
    expect(driver.status_arm_client(saved.merge(subscription_id: "other")).subscription_id).to eq("other")
  end
end

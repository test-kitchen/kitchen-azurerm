require "spec_helper"
require "tmpdir"

RSpec.describe Kitchen::Driver::Azure::GalleryExport do
  SUBSCRIPTION = "00000000-1111-2222-3333-444444444444".freeze
  SCOPE = "/subscriptions/#{SUBSCRIPTION}/resourceGroups".freeze
  SOURCE = "#{SCOPE}/build/providers/Microsoft.Compute/virtualMachines/source".freeze
  DISK = "#{SCOPE}/build/providers/Microsoft.Compute/disks/source-os".freeze
  GALLERY = "#{SCOPE}/images/providers/Microsoft.Compute/galleries/private_gallery".freeze
  DEFINITION = "#{GALLERY}/images/jammy".freeze
  VERSION = "#{DEFINITION}/versions/1.2.3".freeze
  OPERATION = "https://management.azure.com/subscriptions/#{SUBSCRIPTION}/providers/Microsoft.Compute/locations/eastus/operations/publish?api-version=2024-03-03".freeze

  let(:environment) { double(resource_manager_url: "https://management.azure.com") }
  let(:response) { Kitchen::Driver::Azure::Http::Response }
  let(:arm_error) { Kitchen::Driver::Azure::OperationError }
  let(:transient) { Kitchen::Driver::Azure::TransientError }
  let(:client) { instance_double(Kitchen::Driver::Azure::ArmClient, environment:) }
  let(:logger) { instance_spy(Logger) }
  let(:source_state) { { azure_vm_id: "original-vm-id", azure_os_disk_id: DISK, instance_session_id: "source-session" } }
  let(:identity) { Kitchen::Driver::Azure::ExportIdentity.new(source_state) }
  let(:connection) { spy("original SSH connection") }
  let(:config) do
    {
      export_gallery_version_id: VERSION,
      export_prepare_script: File.join(@directory, "prepare.sh"),
      export_journal_directory: File.join(@directory, "exports"),
      export_replication_regions: ["westus"],
      export_timeout: 120,
    }
  end

  around do |example|
    Dir.mktmpdir("azure-gallery-spec") do |directory|
      @directory = directory
      example.run
    end
  end

  before do
    File.write(config.fetch(:export_prepare_script), "echo fixture\n")
    @clock = 0
    allow(Kitchen::Driver::Azure::ExportSession).to receive(:new).and_wrap_original do |create, *args|
      start = @clock
      session = create.call(*args)
      allow(session).to(receive(:monotonic).and_wrap_original { |now| now.call + @clock - start })
      allow(session).to receive(:sleep) { |seconds| @clock += seconds }
      session
    end
    @power = "running"
    @calls = []
    @extra_permissions = ["*"]
    @resources = {
      SOURCE => {
        "location" => "eastus",
        "properties" => {
          "vmId" => "original-vm-id", "hardwareProfile" => { "vmSize" => "Standard_B1s" },
          "osProfile" => { "adminUsername" => "build", "adminPassword" => "transient-password" },
          "storageProfile" => {
            "imageReference" => { "publisher" => "Canonical", "offer" => "0001-com-ubuntu-server-jammy", "sku" => "22_04-lts-gen2" },
            "osDisk" => { "osType" => "Linux", "managedDisk" => { "id" => DISK } },
            "dataDisks" => [],
          }
        },
      },
      DISK => { "properties" => { "hyperVGeneration" => "V2", "architecture" => "x64" } },
      GALLERY => { "properties" => { "sharingProfile" => { "permissions" => "Private" } } },
      DEFINITION => {
        "properties" => { "osType" => "Linux", "osState" => "Generalized", "architecture" => "x64", "hyperVGeneration" => "V2" },
      },
    }
    allow(Time).to receive(:now) { Time.at(1_780_000_000 + @clock) }
    allow(client).to receive(:export_operation_url).with(OPERATION).and_return(OPERATION)
    allow(client).to receive(:export_operation).with(OPERATION) do
      @calls << [:poll, OPERATION]
      json(200, { "status" => "Succeeded" })
    end
    allow(client).to receive(:export_request) do |method, id, **options, &dispatch|
      dispatch&.call
      @calls << [method, id, options]
      case method
      when :get then azure_get(id, options)
      when :put then azure_put(id, options.fetch(:body))
      when :post then azure_post(id)
      when :delete then azure_delete(id)
      end
    end
  end

  def export(source_id = SOURCE)
    candidate = described_class.new(client:, source_id:, identity:, config:, logger:,
      restore_connection: ->(vm) { connection.call(vm) })
    candidate.run
  end

  def json(status, body = nil, headers = {})
    response.new(status, body && JSON.generate(body), headers)
  end

  def azure_get(id, options)
    if id.end_with?("/permissions")
      return json(200, { "value" => [{ "actions" => @extra_permissions, "notActions" => [] }] })
    end

    if id.end_with?("/instanceView")
      power = id.start_with?(SOURCE) ? @power : @copy_power
      return json(200, {
                    "statuses" => [{ "code" => "PowerState/#{power}" }], "osVersion" => "22.04",
                    "vmAgent" => { "statuses" => [{ "code" => "ProvisioningState/succeeded" }] }
                  })
    end

    resource = @resources[id]
    if resource && id == config[:export_gallery_version_id] && options.dig(:query, "$expand") == "ReplicationStatus"
      replication = {
        "aggregatedState" => "Completed",
        "summary" => [
          { "region" => "East US", "state" => "Completed" },
          { "region" => "West US", "state" => @regional_state || "Completed" },
        ],
      }
      resource = resource.merge("properties" => resource.fetch("properties").merge("replicationStatus" => replication))
    end
    json(resource ? 200 : 404, resource)
  end

  def azure_put(id, body)
    properties = body.fetch("properties").merge("provisioningState" => "Succeeded")
    if id.include?("/runCommands/")
      properties["instanceView"] = { "executionState" => "Succeeded", "exitCode" => @prepare_exit || 0 }
    end
    @resources[id] = body.merge("properties" => properties)
    if id.include?("/virtualMachines/") && !id.include?("/runCommands/")
      @copy_power = "running"
    end
    if id == config[:export_gallery_version_id]
      raise transient, "reply lost after Azure accepted the version" if @lose_response
      raise Interrupt if @interrupt_publish

      return json(202, nil, { "azure-asyncoperation" => OPERATION, "retry-after" => "1" })
    end

    json(201)
  end

  def azure_post(id)
    case id
    when "#{SOURCE}/powerOff" then @power = "stopped"
    when "#{SOURCE}/start"
      @power = "running"
      raise transient, "lost the source start response" if @lose_start_response
    when %r{/deallocate\z} then @copy_power = "deallocated"
    end
    json(200)
  end

  def azure_delete(id)
    if @deny_delete
      raise arm_error.new("cleanup denied", status: 403)
    end

    @resources.delete(id)
    @resources.delete_if { |name, _| name.start_with?("#{id}/runCommands/") }
    json(204)
  end

  def writes
    @calls.reject { |method, _| %i{get poll}.include?(method) }
  end

  def journal
    File.read(Dir[File.join(config.fetch(:export_journal_directory), "*.json")].fetch(0))
  end

  it "restores a running source before preparing an isolated copy, then waits and cleans up" do
    expect(export).to eq(VERSION)
    expect(connection).to have_received(:call).once
    expect(@power).to eq("running")
    expect(@resources.keys).to contain_exactly(SOURCE, DISK, GALLERY, DEFINITION, VERSION)

    copied_vm = writes.find { |method, id| method == :put && id.match?(%r{/virtualMachines/[^/]+\z}) }
    stop = writes.find { |method, id| method == :post && id == "#{SOURCE}/powerOff" }
    start = writes.find { |method, id| method == :post && id == "#{SOURCE}/start" }
    snapshot = writes.find { |method, id| method == :put && id.include?("/snapshots/") }
    publication = writes.find { |method, id| method == :put && id == config[:export_gallery_version_id] }
    indices = [stop, snapshot, start, copied_vm, publication].map { |request| writes.index(request) }
    expect(indices).to eq(indices.sort)
    expect(stop.last).to include(query: { "skipShutdown" => "false" })
    expect(snapshot.last).to include(api_version: "2025-01-02")
    expect(copied_vm.last[:body]["properties"]).not_to have_key("osProfile")
    expect(publication.last).to include(headers: { "If-None-Match" => "*" })
    expect(publication.last[:body]["properties"]).to include(
      "storageProfile" => { "source" => { "virtualMachineId" => copied_vm[1] } },
      "publishingProfile" => {
        "excludeFromLatest" => true,
        "targetRegions" => [
          { "name" => "eastus", "regionalReplicaCount" => 1 },
          { "name" => "westus", "regionalReplicaCount" => 1 },
        ],
      }
    )
    expect(@calls).to include([:poll, OPERATION])
    expect(journal).to include(OPERATION)
    expect(journal).not_to include("transient-password", Base64.strict_encode64("echo fixture\n"))
  end

  %w{stopped deallocated}.each do |initial_power|
    it "leaves a source that started #{initial_power} in that state" do
      @power = initial_power
      expect(export).to eq(VERSION)
      expect(writes.none? { |_, id| id.start_with?(SOURCE) }).to be(true)
      expect(connection).not_to have_received(:call)
      expect(@power).to eq(initial_power)
    end
  end

  it "reconciles a lost source start response and checks the transport before publishing" do
    @lose_start_response = true
    expect { export }.to raise_error(Kitchen::UserError, /Source restoration is pending/)
    expect(@power).to eq("running")
    expect(@resources).not_to have_key(VERSION)
    expect(export).to eq(VERSION)
    expect(writes.count { |method, id| method == :post && id == "#{SOURCE}/start" }).to eq(1)
    expect(connection).to have_received(:call).once
  end

  it "restores the running source after a lost snapshot response and reuses the confirmed copy" do
    allow(client).to receive(:export_request).with(:put, %r{/snapshots/}, any_args) do |method, id, **options, &dispatch|
      dispatch&.call
      @calls << [method, id, options]
      azure_put(id, options.fetch(:body))
      raise transient, "lost snapshot response"
    end

    expect { export }.to raise_error(Kitchen::UserError, /Azure connection interrupted/)
    expect(@power).to eq("running")
    expect(export).to eq(VERSION)
    expect(writes.count { |method, id| method == :put && id.include?("/snapshots/") }).to eq(1)
    expect(connection).to have_received(:call).once
  end

  it "allows a new version when capture fails after shutdown but before requesting a snapshot" do
    snapshot_check_failed = false
    allow(client).to receive(:export_request).with(:get, %r{/snapshots/}, any_args) do |_, id, **options|
      unless snapshot_check_failed
        snapshot_check_failed = true
        raise transient, "snapshot lookup failed"
      end
      azure_get(id, options)
    end

    expect { export }.to raise_error(Kitchen::UserError, /Azure connection interrupted/)
    expect(@power).to eq("running")
    expect { export }.to raise_error(Kitchen::UserError, /safe point/)
    expect(writes.count { |method, id| method == :post && id == "#{SOURCE}/powerOff" }).to eq(1)
    expect(@resources).not_to have_key(VERSION)

    next_version = "#{DEFINITION}/versions/1.2.4"
    config[:export_gallery_version_id] = next_version
    expect(export).to eq(next_version)
  end

  it "restores the source even when Azure cannot confirm a snapshot after a lost response" do
    allow(client).to receive(:export_request).with(:put, %r{/snapshots/}, any_args) do |_, id, **options, &dispatch|
      dispatch&.call
      azure_put(id, options.fetch(:body))
      raise transient, "snapshot response lost"
    end
    reads = 0
    allow(client).to receive(:export_request).with(:get, %r{/snapshots/}, any_args) do |_, id, **options|
      reads += 1
      if reads == 2
        expect(options[:api_version]).to eq("2025-01-02")
        raise transient, "snapshot confirmation failed"
      end
      azure_get(id, options)
    end

    expect { export }.to raise_error(Kitchen::UserError, /Azure connection interrupted/)
    expect(@power).to eq("running")
    expect(connection).to have_received(:call).once
    expect { export }.to raise_error(Kitchen::UserError, /safe point/)
    expect(@resources.keys).to contain_exactly(SOURCE, DISK, GALLERY, DEFINITION)
  end

  it "resubmits a temporary disk creation that Azure explicitly throttled" do
    disk_creates = 0
    allow(client).to receive(:export_request).with(:put, %r{/disks/}, any_args) do |_, id, **options, &dispatch|
      dispatch&.call
      disk_creates += 1
      raise arm_error.new("throttled", status: 429, headers: { "retry-after" => "17" }) if disk_creates == 1

      azure_put(id, options.fetch(:body))
    end

    expect { export }.to raise_error(Kitchen::UserError, /throttled.*Retry this export after 17 seconds/)
    expect(@power).to eq("running")
    @clock += 15
    expect { export }.to raise_error(Kitchen::UserError, /after 2 seconds/)
    expect(disk_creates).to eq(1)
    @clock += 2
    expect(export).to eq(VERSION)
    expect(disk_creates).to eq(2)
  end

  it "waits to retry a shutdown that Azure explicitly throttled" do
    stops = 0
    allow(client).to receive(:export_request).with(:post, "#{SOURCE}/powerOff", any_args) do |*, **, &dispatch|
      dispatch&.call
      stops += 1
      raise arm_error.new("throttled", status: 429, headers: { "retry-after" => "17" }) if stops == 1

      azure_post("#{SOURCE}/powerOff")
    end

    expect { export }.to raise_error(Kitchen::UserError, /throttled stop-source.*17 seconds/)
    expect(@power).to eq("running")
    expect(connection).not_to have_received(:call)
    expect { export }.to raise_error(Kitchen::UserError, /throttled stop-source.*17 seconds/)
    expect(stops).to eq(1)
    @clock += 17
    expect(export).to eq(VERSION)
    expect(stops).to eq(2)
  end

  it "cleans up older journals that already restarted the source without a confirmed snapshot" do
    lock = Kitchen::Driver::Azure::ExportJournal.new(config.fetch(:export_journal_directory), environment.resource_manager_url)
    lock.synchronize(SOURCE, VERSION) do
      lock.start("id" => "existing-export", "destination" => VERSION, "stage" => "capture",
        "operations" => { "stop-source" => { "accepted" => true, "done" => true },
                          "start-source" => { "accepted" => true, "done" => true } },
        "resources" => [], "restore" => false)
    end

    expect { export }.to raise_error(Kitchen::UserError, /safe point/)
    expect(writes).to be_empty
    expect(journal).to include('"complete":true')
  end

  it "shows the resolved preparation script path before touching Azure" do
    config[:kitchen_root] = @directory
    config[:export_prepare_script] = "missing/prepare.sh"

    expect { export }.to raise_error(Kitchen::UserError, "Cannot read export_prepare_script at #{File.join(@directory, "missing/prepare.sh")}")
    expect(@calls).to be_empty
  end

  it "rejects attached data disks before making external changes" do
    @resources[SOURCE]["properties"]["storageProfile"]["dataDisks"] = [{ "lun" => 0 }]
    expect { export }.to raise_error(Kitchen::UserError, /no data disks/)
    expect(writes).to be_empty
  end

  it "rejects a wider-sharing gallery before making external changes" do
    @resources[GALLERY]["properties"]["sharingProfile"]["permissions"] = "Community"
    expect { export }.to raise_error(Kitchen::UserError, /Azure RBAC only/)
    expect(writes).to be_empty
  end

  it "checks scoped permissions before making external changes" do
    @extra_permissions = ["*/read"]
    expect { export }.to raise_error(Kitchen::UserError, %r{virtualMachines/powerOff/action})
    expect(writes).to be_empty
  end

  it "preserves an unrelated version at the requested ID" do
    unrelated = { "tags" => { "owner" => "unrelated" } }
    @resources[VERSION] = unrelated
    expect { export }.to raise_error(Kitchen::UserError, /already exists/)
    expect(@resources[VERSION]).to eq(unrelated)
    expect(writes).to be_empty
  end

  it "cleans up a failed preparation and does not run it again for the same version" do
    @prepare_exit = 7
    expect { export }.to raise_error(Kitchen::UserError, /preparation script failed.*exit 7/)
    expect(@resources.keys).to contain_exactly(SOURCE, DISK, GALLERY, DEFINITION)
    expect(@power).to eq("running")
    expect { export }.to raise_error(Kitchen::UserError, /preparation script failed/)
    expect(writes.count { |method, id| method == :put && id.include?("/runCommands/") }).to eq(1)
  end

  it "reconciles the same owned version after a lost publication response" do
    @lose_response = true
    expect { export }.to raise_error(Kitchen::UserError, /Azure connection interrupted/)
    expect(@resources.keys).to include(VERSION)
    expect(export).to eq(VERSION)
    expect(writes.count { |method, id| method == :put && id == config[:export_gallery_version_id] }).to eq(1)
    expect(@resources.keys).to contain_exactly(SOURCE, DISK, GALLERY, DEFINITION, VERSION)
  end

  it "recovers an interruption during the Gallery write without a second PUT" do
    @interrupt_publish = true
    expect { export }.to raise_error(Interrupt)
    expect(export).to eq(VERSION)
    expect(writes.count { |method, id| method == :put && id == config[:export_gallery_version_id] }).to eq(1)
  end

  it "preserves the copy while any intended region is still replicating" do
    @regional_state = "Replicating"
    expect { export }.to raise_error(Kitchen::UserError, /westus=Replicating.*Timed out/)
    expect(writes.none? { |method, _| method == :delete }).to be(true)
    @regional_state = "Completed"
    expect(export).to eq(VERSION)
  end

  it "retries failed cleanup and preserves the published version" do
    @deny_delete = true
    expect { export }.to raise_error(Kitchen::UserError, /HTTP 403/)
    expect(journal).to include('"acknowledged":true')
    expect(journal).not_to include('"complete":true')
    @deny_delete = false
    expect(export).to eq(VERSION)
    expect(writes.count { |method, id| method == :put && id == config[:export_gallery_version_id] }).to eq(1)
    expect(@resources.keys).to contain_exactly(SOURCE, DISK, GALLERY, DEFINITION, VERSION)
  end

  it "finishes cleanup after replication even when the published version is no longer readable" do
    @deny_delete = true
    expect { export }.to raise_error(Kitchen::UserError, /HTTP 403/)
    @deny_delete = false
    expect(client).to receive(:export_request).with(:get, VERSION, any_args) do
      expect(@resources.keys).to contain_exactly(SOURCE, DISK, GALLERY, DEFINITION, VERSION)
      raise arm_error.new("version read denied", status: 403)
    end

    expect { export }.to raise_error(Kitchen::UserError, /HTTP 403/)
    expect(journal).to include('"complete":true')
    expect(@resources.keys).to contain_exactly(SOURCE, DISK, GALLERY, DEFINITION, VERSION)
  end

  it "keeps a version reserved after a lost response and a missing read" do
    allow(client).to receive(:export_request).with(:put, VERSION, any_args) do |method, id, **options, &dispatch|
      dispatch&.call
      @calls << [method, id, options]
      raise transient, "reply lost and no version visible"
    end

    expect { export }.to raise_error(Kitchen::UserError, /Azure connection interrupted/)
    expect { export }.to raise_error(Kitchen::UserError, /waiting for Gallery version/)
    expect(writes.count { |method, id| method == :put && id == config[:export_gallery_version_id] }).to eq(1)
    expect(writes.none? { |method, _| method == :delete }).to be(true)
    reservation = Kitchen::Driver::Azure::ExportJournal.new(config.fetch(:export_journal_directory), environment.resource_manager_url)
    expect do
      reservation.synchronize(SOURCE.sub(/source\z/, "another-source"), VERSION) { raise "should not acquire a reserved version" }
    end.to raise_error(Kitchen::UserError, /reserved by another source/)
  end

  it "locks the same source even when a second runner asks for another version" do
    lock = Kitchen::Driver::Azure::ExportJournal.new(config.fetch(:export_journal_directory), environment.resource_manager_url)
    lock.synchronize(SOURCE.upcase, "#{DEFINITION}/versions/2.0.0") do
      expect { export }.to raise_error(Kitchen::UserError, /already using/)
    end
    expect(writes).to be_empty
  end

  it "resumes a failed token refresh without recording an unsent Gallery PUT" do
    set_env("AZURE_TENANT_ID" => "test", "AZURE_CLIENT_ID" => "test", "AZURE_CLIENT_SECRET" => "fixture")
    arm = Kitchen::Driver::AzureCredentials.new(subscription_id: SUBSCRIPTION, environment: "Azure").arm_client
    auth = stub_request(:post, "https://login.microsoftonline.com/test/oauth2/token")
      .to_return(status: 503, body: '{"error":"temporary","error_description":"private-data"}')
      .then.to_return(body: '{"access_token":"renewed","expires_in":"3600"}')
    put = stub_request(:put, "https://management.azure.com#{VERSION}?api-version=2024-03-03")
      .with(headers: { "Authorization" => "Bearer renewed" }).to_return(status: 201)
    allow(client).to receive(:export_request).with(:put, VERSION, any_args) do |method, id, **options, &dispatch|
      result = arm.export_request(method, id, **options, &dispatch)
      azure_put(id, options.fetch(:body))
      result
    end

    expect { export }.to raise_error(Kitchen::UserError, /HTTP 503/)
    expect(JSON.parse(journal).values.first.fetch("operations")).not_to have_key("publish")
    expect(put).not_to have_been_requested
    expect(export).to eq(VERSION)
    expect(auth).to have_been_requested.twice
    expect(put).to have_been_requested.once
    expect(journal).not_to match(/private-data|renewed|fixture/)
    expect(logger).not_to have_received(:error).with(/private-data|renewed|fixture/)
  end

  it "rechecks a completed attempt without replaying mutations" do
    expect(export).to eq(VERSION)
    @calls.clear
    expect(export).to eq(VERSION)
    @resources.delete(VERSION)
    expect { export }.to raise_error(Kitchen::UserError, /version is missing/)
    expect(writes).to be_empty
  end

  it "rejects the replacement VM at the same source ID on a completed attempt" do
    expect(export).to eq(VERSION)
    @calls.clear
    @resources[SOURCE]["properties"]["vmId"] = "different-vm"
    expect { export }.to raise_error(Kitchen::UserError, /deleted or replaced/)
    expect(writes).to be_empty
  end

  it "never hands off a version from an interrupted attempt on a replacement VM" do
    @lose_response = true
    expect { export }.to raise_error(Kitchen::UserError, /interrupted/)
    @calls.clear
    @resources[SOURCE]["properties"]["vmId"] = "different-vm"
    expect { export }.to raise_error(Kitchen::UserError, /deleted or replaced/)
    expect(writes).to be_empty
  end

  it "refuses to capture a swapped OS disk and restarts the original VM" do
    allow(client).to receive(:export_request).with(:post, "#{SOURCE}/powerOff", any_args) do |*, **, &dispatch|
      dispatch.call
      @resources[SOURCE]["properties"]["storageProfile"]["osDisk"]["managedDisk"]["id"] = "#{DISK}-other"
      azure_post("#{SOURCE}/powerOff")
    end
    expect { export }.to raise_error(Kitchen::UserError, /disk was replaced/)
    expect(@power).to eq("running")
    expect(writes.select { |method, _| method == :put }).to be_empty
  end

  it "requires explicit private permissions before stopping the source" do
    @resources[GALLERY]["properties"].delete("sharingProfile")
    expect { export }.to raise_error(Kitchen::UserError, /Azure RBAC only/)
    expect(@calls).to include([:get, GALLERY, hash_including(query: { "$select" => "Permissions" })])
    expect(writes).to be_empty
  end

  it "rechecks sharing and exclusion after a lost response before handoff" do
    @lose_response = true
    expect { export }.to raise_error(Kitchen::UserError, /interrupted/)
    @resources[VERSION]["properties"]["publishingProfile"]["excludeFromLatest"] = false
    expect { export }.to raise_error(Kitchen::UserError, /exclusion from latest/)
    @resources[VERSION]["properties"]["publishingProfile"]["excludeFromLatest"] = true
    @resources[GALLERY]["properties"]["sharingProfile"]["permissions"] = "Groups"
    expect { export }.to raise_error(Kitchen::UserError, /Azure RBAC only/)
    @resources[GALLERY]["properties"]["sharingProfile"]["permissions"] = "Private"
    expect(export).to eq(VERSION)
    expect(writes.count { |method, id| method == :put && id == VERSION }).to eq(1)
  end

  it "rejects a conflicting capture VM ID despite matching export tags" do
    expect(export).to eq(VERSION)
    @resources[VERSION]["properties"]["storageProfile"]["source"]["virtualMachineId"] = SOURCE
    @calls.clear
    expect { export }.to raise_error(Kitchen::UserError, /another export/)
    expect(writes).to be_empty
  end

  it "refuses cleanup when a disposable resource has changed ownership" do
    @deny_delete = true
    expect { export }.to raise_error(Kitchen::UserError, /HTTP 403/)
    @deny_delete = false
    vm = @resources.keys.find { |id| id.include?("/virtualMachines/tkexp-") }
    @resources.fetch(vm)["tags"] = { "kitchen-export-id" => "foreign" }
    @calls.clear
    expect { export }.to raise_error(Kitchen::UserError, /ownership cannot be confirmed/)
    expect(writes).to be_empty
    expect(@resources).to have_key(vm)
  end

  it "does not interpret invalid JSON during cleanup as resource absence" do
    @deny_delete = true
    expect { export }.to raise_error(Kitchen::UserError, /HTTP 403/)
    @deny_delete = false
    vm = @resources.keys.find { |id| id.include?("/virtualMachines/tkexp-") }
    allow(client).to receive(:export_request).with(:get, vm, any_args).and_return(response.new(200, "invalid-private-data", {}))
    @calls.clear
    expect { export }.to raise_error(Kitchen::UserError, /invalid resource/)
    expect(writes).to be_empty
    expect(journal).not_to include("invalid-private-data")
    expect(logger).not_to have_received(:error).with(/invalid-private-data/)
  end

  it "does not accept empty async status as confirmation and resumes without a second PUT" do
    allow(client).to receive(:export_operation).with(OPERATION).and_return(json(200, {}), json(200, { "status" => "Succeeded" }))
    expect { export }.to raise_error(Kitchen::UserError, /omitted asynchronous/)
    expect(writes.none? { |method, _| method == :delete }).to be(true)
    expect(export).to eq(VERSION)
    expect(writes.count { |method, id| method == :put && id == VERSION }).to eq(1)
  end

  it "blocks recovery from a conflicting persisted journal" do
    expect(export).to eq(VERSION)
    path = Dir[File.join(config.fetch(:export_journal_directory), "*.json")].fetch(0)
    File.write(path, journal.sub(SOURCE, "#{SOURCE}-other"))
    @calls.clear
    expect { export }.to raise_error(Kitchen::UserError, /invalid ownership/)
    expect(@calls).to be_empty
    File.write(path, "invalid-private-journal")
    expect { export }.to raise_error(Kitchen::UserError, /Cannot parse Azure export journal/)
    expect(@calls).to be_empty
  end

  it "requires removal of build access without publishing the script or credentials to logs" do
    File.write(config.fetch(:export_prepare_script), "echo private-fixture")
    @prepare_exit = 1
    expect { export }.to raise_error(Kitchen::UserError, /preparation script failed/)
    request = writes.find { |method, id| method == :put && id.include?("/runCommands/") }
    script = request.last.dig(:body, "properties", "source", "script")
    expect(script).to include("KITCHEN_EXPORT_BUILD_USER=build", ".ssh/authorized_keys", "ovf-env.xml",
      "/etc/machine-id", "/etc/ssh/ssh_host_", "/var/lib/cloud/instance", "pipefail")
    encoded = Base64.strict_encode64("echo private-fixture")
    expect(script).to include(encoded)
    expect(journal).not_to include(encoded)
    expect(logger).not_to have_received(:error).with(/#{Regexp.escape(encoded)}|private-fixture|transient-password/)
    expect(@resources).not_to have_key(VERSION)
  end

  it "rejects a foreign command even if it returns exit zero" do
    allow(client).to receive(:export_request).with(:put, %r{/runCommands/}, any_args) do |_, id, **options, &dispatch|
      dispatch.call
      azure_put(id, options.fetch(:body).merge("tags" => { "kitchen-export-id" => "someone-else" }))
    end
    expect { export }.to raise_error(Kitchen::UserError, /ownership cannot be confirmed/)
    expect(@resources).not_to have_key(VERSION)
    expect(writes.none? { |_, id| id.end_with?("/generalize") }).to be(true)
  end

  it "cleans up when Azure rejects guest preparation without returning an exit code" do
    allow(client).to receive(:export_request).with(:put, %r{/runCommands/}, any_args) do |_, id, **options, &dispatch|
      dispatch.call
      result = azure_put(id, options.fetch(:body))
      @resources[id]["properties"] = { "provisioningState" => "Failed" }
      result
    end
    expect { export }.to raise_error(Kitchen::UserError, /failed to provision the guest/)
    expect(@resources.keys).to contain_exactly(SOURCE, DISK, GALLERY, DEFINITION)
  end

  def alter_journal
    path = Dir[File.join(config.fetch(:export_journal_directory), "*.json")].fetch(0)
    attempts = JSON.parse(journal)
    yield attempts.fetch(VERSION.downcase)
    File.write(path, JSON.generate(attempts))
  end

  it "requires the VM and disk captured at creation before the first shutdown" do
    @resources[SOURCE]["properties"]["vmId"] = "recreated"
    expect { export }.to raise_error(Kitchen::UserError, /one Kitchen created/)
    expect(writes).to be_empty
  end

  it "requires creation evidence for new exports" do
    source_state.delete(:azure_vm_id)
    expect { export }.to raise_error(Kitchen::UserError, /Create a new source/)
    expect(writes).to be_empty
  end

  it "rechecks the disk and source power on retry and after cleanup" do
    @regional_state = "Replicating"
    expect { export }.to raise_error(Kitchen::UserError, /Timed out/)
    @regional_state = "Completed"
    @power = "stopped"
    expect { export }.to raise_error(Kitchen::UserError, /power state/)
    @power = "running"
    disk = @resources[SOURCE].dig("properties", "storageProfile", "osDisk", "managedDisk")
    disk["id"] = "#{DISK}-swapped"
    expect { export }.to raise_error(Kitchen::UserError, /disk was replaced/)
    disk["id"] = DISK
    expect(export).to eq(VERSION)
    disk["id"] = "#{DISK}-swapped"
    expect { export }.to raise_error(Kitchen::UserError, /disk was replaced/)
  end

  it "does not retire an attempt when token acquisition fails before shutdown" do
    blocked = true
    allow(client).to receive(:export_request).with(:post, "#{SOURCE}/powerOff", any_args) do |_, id, **, &dispatch|
      raise arm_error.new("no token", status: 503) if blocked

      dispatch.call
      azure_post(id)
    end
    expect { export }.to raise_error(Kitchen::UserError, /503/)
    expect(JSON.parse(journal).values.first).to include("operations" => {}, "restore" => false)
    expect(writes).to be_empty
    blocked = false
    expect(export).to eq(VERSION)
  end

  it "rechecks restart permission when a new runner retries throttled shutdown" do
    expect(client).to receive(:export_request).with(:post, "#{SOURCE}/powerOff", any_args).once do |*, **, &dispatch|
      dispatch.call
      raise arm_error.new("throttled", status: 429)
    end
    expect { export }.to raise_error(Kitchen::UserError, /throttled/)
    @clock += 20
    @extra_permissions = ["Microsoft.Compute/virtualMachines/powerOff/action", "*/read"]
    expect { export }.to raise_error(Kitchen::UserError, %r{virtualMachines/start/action})
    expect(@power).to eq("running")
  end

  it "uses original resource keys when resuming cleanup with different ARM capitalisation" do
    @deny_delete = true
    expect { export }.to raise_error(Kitchen::UserError, /403/)
    @deny_delete = false
    expect(export(SOURCE.upcase)).to eq(VERSION)
    expect(@resources.keys).to contain_exactly(SOURCE, DISK, GALLERY, DEFINITION, VERSION)
  end

  context "when resuming a legacy deletion with no recorded polling protocol" do
    let(:copy) { @resources.keys.find { |id| id.match?(%r{/virtualMachines/tkexp-[^/]+$}) } }

    before do
      @deny_delete = true
      expect { export }.to raise_error(Kitchen::UserError, /403/)
      @deny_delete = false
      alter_journal do |attempt|
        attempt["operations"]["delete-vm"] = { "url" => OPERATION, "poll_after" => 0, "accepted" => true }
      end
      @calls.clear
    end

    it "accepts a terminal 204 only after confirming the VM is absent" do
      azure_delete(copy)
      expect(client).to receive(:export_operation).with(OPERATION).and_return(json(204))
      expect(export).to eq(VERSION)
      expect(@calls).to include([:get, copy, anything])
      expect(writes).not_to include([:delete, copy, anything])
      expect(JSON.parse(journal).values.first.dig("operations", "delete-vm", "done")).to be(true)
      expect(@resources.keys).to contain_exactly(SOURCE, DISK, GALLERY, DEFINITION, VERSION)
    end

    it "does not accept an empty 200 even when a VM is absent" do
      azure_delete(copy)
      expect(client).to receive(:export_operation).with(OPERATION).and_return(json(200))
      expect { export }.to raise_error(Kitchen::UserError, /operation status/)
      expect(writes).to be_empty
    end

    it "does not accept a 204 while the VM is still present" do
      expect(client).to receive(:export_operation).with(OPERATION).and_return(json(204))
      expect { export }.to raise_error(Kitchen::UserError, /operation status/)
      expect(writes).to be_empty
    end
  end

  it "refuses to publish a copy prepared by a legacy command" do
    allow(client).to receive(:export_request).with(:put, VERSION, any_args).and_raise(arm_error.new("token", status: 503))
    expect { export }.to raise_error(Kitchen::UserError, /503/)
    alter_journal { |attempt| attempt.delete("preparation_version") }
    expect { export }.to raise_error(Kitchen::UserError, /Legacy guest preparation/)
    expect(@resources.keys).to contain_exactly(SOURCE, DISK, GALLERY, DEFINITION)
  end

  it "reconciles submitted legacy versions without authorising handoff or a new write" do
    @lose_response = true
    expect { export }.to raise_error(Kitchen::UserError, /interrupted/)
    alter_journal do |attempt|
      attempt.delete("identity")
      attempt.delete("preparation_version")
    end
    @regional_state = "Replicating"
    expect { export }.to raise_error(Kitchen::UserError, /Timed out/)
    expect(writes.none? { |method, _| method == :delete }).to be(true)
    @regional_state = "Completed"
    expect { export }.to raise_error(Kitchen::UserError, /guest preparation/)
    expect(@resources.keys).to contain_exactly(SOURCE, DISK, GALLERY, DEFINITION, VERSION)
    expect(writes.count { |method, id| method == :put && id == VERSION }).to eq(1)
  end

  it "checks sharing again at the first handoff after deleting temporary resources" do
    allow(client).to receive(:export_request).with(:delete, anything, any_args) do |_, id, **, &dispatch|
      dispatch.call
      @resources[GALLERY]["properties"]["sharingProfile"]["permissions"] = "Community"
      azure_delete(id)
    end
    expect { export }.to raise_error(Kitchen::UserError, /RBAC/)
    expect(@resources.keys).to contain_exactly(SOURCE, DISK, GALLERY, DEFINITION, VERSION)
  end

  it "rejects contradictory private and community metadata" do
    @resources[GALLERY]["properties"]["sharingProfile"]["communityGalleryInfo"] = { "communityGalleryEnabled" => true }
    expect { export }.to raise_error(Kitchen::UserError, /RBAC/)
    expect(writes).to be_empty
  end

  %w{excludeFromLatest regionalExcludeFromLatest}.each do |flag|
    it "checks regional #{flag} despite global exclusion" do
      @lose_response = true
      expect { export }.to raise_error(Kitchen::UserError, /interrupted/)
      @resources[VERSION].dig("properties", "publishingProfile", "targetRegions").first[flag] = false
      expect { export }.to raise_error(Kitchen::UserError, /latest/)
    end
  end

  it "honours exclusion in every target even if the global default includes the version" do
    expect(export).to eq(VERSION)
    profile = @resources[VERSION].dig("properties", "publishingProfile")
    profile["excludeFromLatest"] = false
    east, west = profile.fetch("targetRegions")
    east["regionalExcludeFromLatest"] = true
    west["excludeFromLatest"] = true
    expect(export).to eq(VERSION)
    west.delete("excludeFromLatest")
    expect { export }.to raise_error(Kitchen::UserError, /exclusion from latest/)
  end

  it "requires an operation status even if a resource appears to be provisioned" do
    allow(client).to receive(:export_operation).and_return(json(200, { "properties" => { "provisioningState" => "Succeeded" } }))
    expect { export }.to raise_error(Kitchen::UserError, /asynchronous operation status/)
  end

  it "requires explicit completion on a legacy operation with an unknown polling protocol" do
    @regional_state = "Replicating"
    expect { export }.to raise_error(Kitchen::UserError, /Timed out/)
    alter_journal do |attempt|
      operation = attempt.dig("operations", "publish")
      operation.delete("async")
      operation.merge!("done" => false, "poll_after" => 0)
    end
    @regional_state = "Completed"
    allow(client).to receive(:export_operation).and_return(json(200, {}))
    expect { export }.to raise_error(Kitchen::UserError, /asynchronous operation status/)
  end

  it "does not submit a Gallery version after a generalisation without confirmation" do
    allow(client).to receive(:export_request).with(:post, %r{/generalize$}, any_args) do |*, **, &dispatch|
      dispatch.call
      json(202)
    end
    expect { export }.to raise_error(Kitchen::UserError, /did not confirm generalisation/)
    expect(@resources).not_to have_key(VERSION)
  end

  it "rechecks target regions even when the previous replication summary was complete" do
    expect(export).to eq(VERSION)
    @resources[VERSION].dig("properties", "publishingProfile", "targetRegions").pop
    expect { export }.to raise_error(Kitchen::UserError, /no longer ready/)
  end

  context "when Core requests verified publication" do
    let(:verified) do
      source_state.merge(subscription_id: SUBSCRIPTION, azure_environment: "Azure", azure_resource_group_name: "build",
        vm_name: "source", server_id: "test", last_action: "verify", last_action_id: "verified")
    end
    let(:driver) { build_driver(**config) }

    before do
      allow(driver).to receive(:status_arm_client).and_return(client)
      @power = "stopped"
    end

    it "cannot promote a snapshot export even after a successful verification" do
      expect(driver.package(verified.merge(last_action: "create"))).to eq(VERSION)
      @calls.clear
      expect { driver.publish(verified) }.to raise_error(Kitchen::UserError, /separate versions/)
      expect(@calls).to be_empty
    end

    it "permits a retry only for the original session and verification" do
      @lose_response = true
      expect { driver.publish(verified) }.to raise_error(Kitchen::UserError, /interrupted/)
      expect { driver.package(verified) }.to raise_error(Kitchen::UserError, /separate versions/)
      expect(driver.publish(verified)).to eq(VERSION)
      expect(driver.publish(verified)).to eq(VERSION)
      @calls.clear
      expect { driver.publish(verified.merge(last_action_id: "reverified")) }.to raise_error(Kitchen::UserError, /original export session/)
      expect { driver.publish(verified.merge(instance_session_id: "new")) }.to raise_error(Kitchen::UserError, /original export session/)
      expect(@calls).to be_empty
    end

    it "does not hand off an interrupted publication after re-verification" do
      @lose_response = true
      expect { driver.publish(verified) }.to raise_error(Kitchen::UserError, /interrupted/)
      expect { driver.publish(verified.merge(last_action_id: "new")) }.to raise_error(Kitchen::UserError, /original export session/)
      expect(@resources.keys).to contain_exactly(SOURCE, DISK, GALLERY, DEFINITION, VERSION)
      expect(writes.count { |method, id| method == :put && id == VERSION }).to eq(1)
    end
  end
end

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
    allow(client).to receive(:export_request) do |method, id, **options|
      @calls << [method, id, options]
      case method
      when :get then azure_get(id, options)
      when :put then azure_put(id, options.fetch(:body))
      when :post then azure_post(id)
      when :delete then azure_delete(id)
      end
    end
  end

  def export
    candidate = described_class.new(client:, source_id: SOURCE, config:, logger:,
      restore_connection: ->(vm) { connection.call(vm) })
    allow(candidate).to receive(:monotonic) { @clock }
    allow(candidate).to receive(:sleep) { |seconds| @clock += seconds }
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
    allow(client).to receive(:export_request).with(:put, %r{/snapshots/}, any_args) do |method, id, **options|
      @calls << [method, id, options]
      azure_put(id, options.fetch(:body))
      raise transient, "lost snapshot response"
    end

    expect { export }.to raise_error(Kitchen::UserError, /lost snapshot response/)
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

    expect { export }.to raise_error(Kitchen::UserError, /snapshot lookup failed/)
    expect(@power).to eq("running")
    expect { export }.to raise_error(Kitchen::UserError, /safe point/)
    expect(writes.count { |method, id| method == :post && id == "#{SOURCE}/powerOff" }).to eq(1)
    expect(@resources).not_to have_key(VERSION)

    next_version = "#{DEFINITION}/versions/1.2.4"
    config[:export_gallery_version_id] = next_version
    expect(export).to eq(next_version)
  end

  it "restores the source even when Azure cannot confirm a snapshot after a lost response" do
    allow(client).to receive(:export_request).with(:put, %r{/snapshots/}, any_args) do |_, id, **options|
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

    expect { export }.to raise_error(Kitchen::UserError, /snapshot response lost/)
    expect(@power).to eq("running")
    expect(connection).to have_received(:call).once
    expect { export }.to raise_error(Kitchen::UserError, /safe point/)
    expect(@resources.keys).to contain_exactly(SOURCE, DISK, GALLERY, DEFINITION)
  end

  it "resubmits a temporary disk creation that Azure explicitly throttled" do
    disk_creates = 0
    allow(client).to receive(:export_request).with(:put, %r{/disks/}, any_args) do |_, id, **options|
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
    allow(client).to receive(:export_request).with(:post, "#{SOURCE}/powerOff", any_args) do |*, **|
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
    expect { export }.to raise_error(Kitchen::UserError, /reply lost.*same export/)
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
    expect { export }.to raise_error(Kitchen::UserError, /cleanup denied/)
    expect(journal).to include('"acknowledged":true')
    expect(journal).not_to include('"complete":true')
    @deny_delete = false
    expect(export).to eq(VERSION)
    expect(writes.count { |method, id| method == :put && id == config[:export_gallery_version_id] }).to eq(1)
    expect(@resources.keys).to contain_exactly(SOURCE, DISK, GALLERY, DEFINITION, VERSION)
  end

  it "finishes cleanup after replication even when the published version is no longer readable" do
    @deny_delete = true
    expect { export }.to raise_error(Kitchen::UserError, /cleanup denied/)
    @deny_delete = false
    expect(client).not_to receive(:export_request).with(:get, VERSION, any_args)

    expect(export).to eq(VERSION)
    expect(@resources.keys).to contain_exactly(SOURCE, DISK, GALLERY, DEFINITION, VERSION)
  end

  it "keeps a version reserved after a lost response and a missing read" do
    allow(client).to receive(:export_request).with(:put, VERSION, any_args) do |method, id, **options|
      @calls << [method, id, options]
      raise transient, "reply lost and no version visible"
    end

    expect { export }.to raise_error(Kitchen::UserError, /no version visible/)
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
end

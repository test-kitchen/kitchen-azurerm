require "kitchen/cli"

RSpec.describe "Azure image publication" do
  let(:subscription) { "00000000-1111-2222-3333-444444444444" }
  let(:source) { "/subscriptions/#{subscription}/resourceGroups/build/providers/Microsoft.Compute/virtualMachines/source" }
  let(:version) { "/subscriptions/#{subscription}/resourceGroups/images/providers/Microsoft.Compute/galleries/private/images/jammy/versions/1.2.3" }
  let(:state) do
    {
      subscription_id: subscription, azure_environment: "Azure", azure_resource_group_name: "build",
      vm_name: "source", server_id: "test-session"
    }
  end

  it "rejects incomplete verification and pending destruction before resolving credentials" do
    driver = build_driver
    expect(Kitchen::Driver::AzureCredentials).not_to receive(:new)
    verified = state.merge(last_action: "verify", last_action_id: "verification", instance_session_id: "session")
    [state, verified.merge(instance_session_id: nil), verified.merge(last_action_id: " "), verified.merge(last_error: "failed"), verified.merge(verification_in_progress: true),
     verified.merge(publication_cleanup_pending: true)].each do |invalid|
       expect { driver.publish(invalid) }.to raise_error(Kitchen::UserError)
     end
  end

  it "passes the exact version to both fresh VM templates with new SSH settings" do
    [{}, { vnet_id: "/subscriptions/x/resourceGroups/y/providers/Microsoft.Network/virtualNetworks/vnet", subnet_id: "test" }].each_with_index do |network, i|
      key_path = File.join(ENV.fetch("HOME"), "key#{i}")
      File.write(key_path, "unused test key")
      File.write("#{key_path}.pub", "ssh-rsa FIXTURE#{i}")
      driver = build_driver(**network, image_id: version, username: "fresh#{i}", trusted_launch: true, encryption_at_host: true,
        transport: transport_double(name: "Ssh", ssh_key: key_path))
      params = driver.build_deployment_parameters(uuid: "fresh#{i}", vm_name: "fresh#{i}")
      properties = driver.deployment(params).fetch("properties")
      vm = vm_resource(properties.fetch("template")).fetch("properties")
      expect(properties.dig("parameters", "imageId", "value")).to eq(version)
      expect(vm.dig("storageProfile", "imageReference")).to eq("id" => "[parameters('imageId')]")
      expect(vm.dig("storageProfile", "osDisk", "createOption")).to eq("FromImage")
      expect(vm.dig("osProfile", "linuxConfiguration", "ssh", "publicKeys", 0, "keyData")).to eq("ssh-rsa FIXTURE#{i}")
      expect(properties.dig("parameters", "adminUsername", "value")).to eq("fresh#{i}")
      expect(vm.fetch("securityProfile")).to include("securityType" => "TrustedLaunch", "encryptionAtHost" => true)
    end
  end

  context "with Core publication commands" do
    let(:file) { Kitchen::StateFile.new(Dir.pwd, "default-jammy") }
    let(:exporter) { instance_double(Kitchen::Driver::Azure::GalleryExport) }

    around do |example|
      Dir.mktmpdir("azure-publish") do |root|
        Dir.chdir(root) do
          File.write("kitchen.yml", <<~YAML)
            driver:
              name: azurerm
              subscription_id: #{subscription}
            provisioner:
              name: shell
            transport:
              name: dummy
            verifier:
              name: dummy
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
      skip "Core lacks verification-aware publication" unless Kitchen::CLI.method_defined?(:publish)
      set_env("AZURE_TENANT_ID" => "test", "AZURE_CLIENT_ID" => "test", "AZURE_CLIENT_SECRET" => "synthetic")
    end

    it "resumes an interrupted build through publish without replacing its verified source" do
      instance = Kitchen::Config.new.instances.first
      expect(instance.driver).to receive(:destroy).once
      expect(instance.driver).to receive(:create) { |data| data.merge!(state) }
      allow(instance.provisioner).to receive(:call)
      expect(instance.verifier).to receive(:call).once
      expect(Kitchen::Driver::Azure::GalleryExport).to receive(:new).twice.with(hash_including(source_id: source)).and_return(exporter)
      attempts = 0
      allow(exporter).to receive(:run) do
        attempts += 1
        raise Kitchen::UserError, "replication timed out" if attempts == 1

        version
      end
      expect { instance.build }.to raise_error(Kitchen::ActionFailed, /replication timed out/)
      verified = file.read
      expect(verified).to include(last_action: "verify", server_id: "test-session")
      Kitchen::CLI.start(%w{publish default-jammy})
      expect(attempts).to eq(2)
      expect(file.read).to eq(verified)
    end

    it "keeps the source state if the resource group policy prevents automatic cleanup" do
      settings = YAML.safe_load_file("kitchen.yml")
      settings.fetch("driver").merge!("explicit_resource_group_name" => "build",
        "destroy_explicit_resource_group" => false, "destroy_resource_group_contents" => false)
      File.write("kitchen.yml", YAML.dump(settings))
      instance = Kitchen::Config.new.instances.first
      driver = instance.driver
      allow(driver).to receive(:create) { |data| data.merge!(state) }
      allow(instance.provisioner).to receive(:call)
      allow(instance.verifier).to receive(:call)
      expect(driver).to receive(:publish).and_return(version)
      expect(driver).not_to receive(:delete_resource_group_async)
      expect { instance.build }.to raise_error(Kitchen::ActionFailed, /Source retained/)
      expect(file.read).to include(publication_cleanup_pending: true, server_id: "test-session")
    end

    it "lets Core remove the verified source only after a successful export" do
      instance = Kitchen::Config.new.instances.first
      allow(instance.provisioner).to receive(:call)
      expect(instance.driver).to receive(:destroy).ordered
      expect(instance.driver).to(receive(:create).ordered { |data| data.merge!(state) })
      expect(instance.verifier).to receive(:call).ordered
      expect(Kitchen::Driver::Azure::GalleryExport).to receive(:new).with(hash_including(source_id: source)).and_return(exporter)
      expect(exporter).to receive(:run).ordered.and_return(version)
      expect(instance.driver).to receive(:destroy).with(hash_including(server_id: "test-session")).ordered
      instance.build
      expect(file.read).to be_empty
    end
  end
end

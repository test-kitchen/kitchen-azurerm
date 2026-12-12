require "spec_helper"
require "kitchen/cli"

RSpec.describe "kitchen package with the AzureRM driver" do
  it "dispatches saved VM identity and cloud to the export hook" do
    Dir.mktmpdir("azure-package-command") do |directory|
      Dir.chdir(directory) do
        File.write("kitchen.yml", <<~YAML)
          ---
          driver:
            name: azurerm
            subscription_id: different-config-subscription
          provisioner:
            name: shell
          platforms:
            - name: jammy
          suites:
            - name: default
        YAML
        subscription = "00000000-1111-2222-3333-444444444444"
        Kitchen::StateFile.new(directory, "default-jammy").write(
          vm_name: "real-source", server_id: "vmsynthetic", subscription_id: subscription,
          azure_environment: "AzureUSGovernment", azure_resource_group_name: "saved-rg"
        )
        export = instance_double(Kitchen::Driver::Azure::GalleryExport)
        expect(export).to receive(:run).and_return("exact-version")
        expect(Kitchen::Driver::Azure::GalleryExport).to receive(:new).with(
          hash_including(
            source_id: "/subscriptions/#{subscription}/resourceGroups/saved-rg/providers/Microsoft.Compute/virtualMachines/real-source",
            client: have_attributes(environment: have_attributes(resource_manager_url: "https://management.usgovcloudapi.net"))
          )
        ).and_return(export)

        command = Kitchen::CLI.method_defined?(:export_snapshot) ? %w{snapshot export} : %w{package}
        Kitchen::CLI.start(command + ["default-jammy"])
      end
    end
  end
end

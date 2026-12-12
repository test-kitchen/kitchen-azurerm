require "kitchen/transport/ssh"

RSpec.describe Kitchen::Driver::Azure::SourceConnection do
  subject(:restore) { described_class.new(client, instance, state, config) }

  let(:client) { instance_double(Kitchen::Driver::Azure::ArmClient) }
  let(:transport) { Kitchen::Transport::Ssh.new }
  let(:instance) { instance_double(Kitchen::Instance, name: "source", transport: transport) }
  let(:state) { { hostname: "192.0.2.1", server_id: "original", instance_session_id: "current" } }
  let(:config) { { kitchen_root: ENV.fetch("HOME") } }
  let(:file) { Kitchen::StateFile.new(config[:kitchen_root], "source") }
  let(:vm) do
    { "properties" => { "networkProfile" => { "networkInterfaces" => [
      { "id" => "unused" }, { "id" => "nic", "properties" => { "primary" => true } }
    ] } } }
  end
  let(:address) { { "privateIPAddress" => "192.0.2.1", "primary" => true } }

  def network_response(id, properties)
    allow(client).to receive(:export_request).with(:get, id, api_version: Kitchen::Driver::Azure::ArmClient::NETWORK_API_VERSION) do
      Kitchen::Driver::Azure::Http::Response.new(200, JSON.generate({ "id" => id, "properties" => properties }), {})
    end
  end

  before do
    file.write(state)
    network_response("nic", "ipConfigurations" => [{ "properties" => {} }, { "properties" => address }])
    expect(Net::SSH).not_to receive(:start)
  end

  it "discards a cached transport even when the VM has kept its address" do
    old = transport.connection(state)
    expect(old).to receive(:close)
    allow(transport).to receive(:connection).and_wrap_original do |connect, data|
      connection = connect.call(data)
      expect(connection).not_to equal(old)
      expect(connection).to receive(:wait_until_ready)
      connection
    end
    restore.call(vm)
  end

  it "persists the primary public FQDN before checking readiness" do
    config[:use_fqdn_hostname] = true
    address["publicIPAddress"] = { "id" => "public" }
    network_response("public", "dnsSettings" => { "fqdn" => "restored.example" })
    ready = instance_double(Kitchen::Transport::Ssh::Connection)
    expect(ready).to receive(:wait_until_ready) { expect(file.read[:hostname]).to eq("restored.example") }
    expect(transport).to receive(:connection).with(hash_including(hostname: "restored.example")).and_return(ready)
    restore.call(vm)
    expect(state).to eq(file.read)
  end

  it "preserves state belonging to a newer session" do
    file.write(state.merge(instance_session_id: "next"))
    address["privateIPAddress"] = "192.0.2.9"
    expect(transport).not_to receive(:connection)
    expect { restore.call(vm) }.to raise_error(Kitchen::UserError, /state changed/)
    expect(file.read).to eq(state.merge(instance_session_id: "next"))
  end

  it "does not expose credentials in a transport error" do
    allow(transport).to receive(:connection).and_raise("sensitive-password")
    expect { restore.call(vm) }.to raise_error(Kitchen::UserError, /Could not reconnect/) { |error|
      expect(error.message).not_to include("sensitive-password")
      expect(error.cause).to be_nil
    }
  end

  it "checks the saved session even when the address is unchanged" do
    file.write(state.merge(instance_session_id: "new"))
    expect(transport).not_to receive(:connection)
    expect { restore.call(vm) }.to raise_error(Kitchen::UserError, /state changed/)
  end

  %w{nic public}.each do |name|
    it "rejects mismatched #{name} responses before changing state or contacting the guest" do
      address["publicIPAddress"] = { "id" => "public" }
      data = { "id" => "different", "properties" => { "ipAddress" => "192.0.2.9" } }
      allow(client).to receive(:export_request).with(:get, name, any_args)
        .and_return(Kitchen::Driver::Azure::Http::Response.new(200, JSON.generate(data), {}))
      expect(transport).not_to receive(:connection)
      expect { restore.call(vm) }.to raise_error(Kitchen::UserError, /network resource/)
      expect(file.read[:hostname]).to eq("192.0.2.1")
    end
  end
end

# frozen_string_literal: true

# Atlas's staging reset needs the system token, so Reset.clean sends it when
# the host has one, and keeps optional auth otherwise.
RSpec.describe AtlasRb::Reset do
  let(:proxy) { double(get: double(body: "")) }

  def with_credential(token)
    stub_const("Rails", double(application: double(credentials: double(atlas_system_token: token))))
  end

  it "uses the system connection when the system token is configured" do
    with_credential("system-token")
    allow(described_class).to receive(:system_connection).and_return(proxy)

    described_class.clean(on_behalf_of: "000000004")

    expect(described_class).to have_received(:system_connection).with({}, on_behalf_of: "000000004")
    expect(proxy).to have_received(:get).with("/reset")
  end

  it "keeps optional auth when the credential is blank" do
    with_credential(nil)
    allow(described_class).to receive(:connection).and_return(proxy)

    described_class.clean(nuid: "000000002")

    expect(described_class).to have_received(:connection)
      .with({}, "000000002", on_behalf_of: nil, auth: :optional)
  end

  it "keeps optional auth when Rails is not loaded" do
    hide_const("Rails")
    allow(described_class).to receive(:connection).and_return(proxy)

    described_class.clean

    expect(described_class).to have_received(:connection).with({}, nil, on_behalf_of: nil, auth: :optional)
  end
end

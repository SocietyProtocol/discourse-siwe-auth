# frozen_string_literal: true

require "rails_helper"

RSpec.describe DiscourseSiwe::IdentityResolver do
  let(:wallet) { "0x#{"a" * 40}" }
  # An address set by the admin may be internal.
  let(:rpc_url) { "http://10.0.0.5:8545/" }
  let(:metadata) { { name: "Zoë", bio: "hi", image: "ipfs://bafypicture" }.to_json }

  before do
    SiteSetting.siwe_society_enabled = true
    SiteSetting.siwe_identity_resolution_mode = "rpc"
    SiteSetting.siwe_ethereum_rpc_url = rpc_url
  end

  def abi_string(text)
    hex = text.unpack1("H*")
    "0x#{32.to_s(16).rjust(64, "0")}#{text.bytesize.to_s(16).rjust(64, "0")}#{hex.ljust((hex.size / 64.0).ceil * 64, "0")}"
  end

  def resolve(metadata_uri)
    stub_request(:post, rpc_url).to_return do |request|
      data = JSON.parse(request.body)["params"][0]["data"]
      result = data.start_with?("0x#{described_class::URI_SELECTOR}") ? abi_string(metadata_uri) : "0x#{"7".rjust(64, "0")}"
      { status: 200, body: { jsonrpc: "2.0", id: 1, result: result }.to_json }
    end
    described_class.resolve(wallet)
  end

  def expect_no_metadata(profile)
    expect(profile).to include(badge_id: "7", name: nil, bio: nil, avatar: nil)
  end

  it "reads metadata from the IPFS gateway" do
    stub_request(:get, "https://ipfs.filebase.io/ipfs/bafymeta").to_return(body: metadata)

    expect(resolve("ipfs://bafymeta")).to include(
      badge_id: "7",
      name: "Zoë",
      bio: "hi",
      avatar: "https://ipfs.filebase.io/ipfs/bafypicture",
    )
  end

  it "reads metadata from another public https address" do
    stub_request(:get, "https://example.com/7.json?v=1").to_return(body: metadata)

    expect(resolve("https://example.com/7.json?v=1")).to include(name: "Zoë")
  end

  %w[
    http://example.com/7.json
    https://example.com:8443/7.json
    https://127.0.0.1/7.json
    https://169.254.169.254/7.json
    https://[::1]/7.json
  ].each do |url|
    it "does not request #{url}" do
      request = stub_request(:get, url).to_return(body: metadata)

      expect_no_metadata(resolve(url))
      expect(request).not_to have_been_requested
    end
  end

  %w[127.0.0.1 10.0.0.1 169.254.169.254 ::1 fd00::1 fe80::1].each do |ip|
    it "does not connect to a host name that points to #{ip}" do
      stub_request(:get, "https://example.com/7.json").to_return(body: metadata)

      FinalDestination::TestHelper.stub_to_fail do
        FinalDestination::SSRFDetector.stubs(:lookup_ips).returns([ip])
        expect_no_metadata(resolve("https://example.com/7.json"))
      end
    end
  end

  it "does not follow a redirect" do
    stub_request(:get, "https://example.com/7.json").to_return(
      status: 302,
      headers: { "Location" => "https://example.org/7.json" },
      body: metadata,
    )
    target = stub_request(:get, "https://example.org/7.json").to_return(body: metadata)

    expect_no_metadata(resolve("https://example.com/7.json"))
    expect(target).not_to have_been_requested
  end

  it "ignores metadata over the size limit" do
    large = { name: "Ada", padding: "x" * 1.megabyte }.to_json
    stub_request(:get, "https://example.com/7.json").to_return(body: large)

    expect_no_metadata(resolve("https://example.com/7.json"))
  end

  it "gives up after the total time limit" do
    stub_const(described_class, :METADATA_TIMEOUT, 0.1) do
      stub_request(:get, "https://example.com/7.json").to_return do
        sleep 1
        { body: metadata }
      end

      expect_no_metadata(resolve("https://example.com/7.json"))
    end
  end

  it "ignores an error page and JSON that is not an object" do
    stub_request(:get, "https://example.com/7.json").to_return(
      { status: 404, body: metadata },
      { body: '["Ada"]' },
      { body: "not json" },
    )

    3.times { expect_no_metadata(resolve("https://example.com/7.json")) }
  end
end

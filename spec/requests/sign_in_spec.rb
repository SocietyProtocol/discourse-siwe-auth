# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Sign-in with Ethereum" do
  let(:key) { Eth::Key.new }
  let(:address) { key.address.to_s }
  let(:wallet) { address.downcase }
  let(:rpc_url) { "https://rpc.example.com/" }

  before do
    SiteSetting.discourse_siwe_enabled = true
    SiteSetting.siwe_society_enabled = false
  end

  # A session of its own, for a second browser.
  def browser
    open_session { |s| s.host!(Discourse.current_hostname) }
  end

  def fetch_message(session = self, account: address, chain_id: 1)
    session.get "/discourse-siwe/message.json",
                params: {
                  eth_account: account,
                  chain_id: chain_id,
                }
    session.response.parsed_body["message"]
  end

  def callback(message, signature, session = self)
    session.post "/auth/siwe/callback",
                 params: {
                   eth_message: message&.gsub("\n", "\r\n"),
                   eth_signature: signature,
                 }
  end

  def sign(message)
    "0x#{key.personal_sign(message).delete_prefix("0x")}"
  end

  def expect_failure(reason)
    expect(response).to redirect_to(%r{/auth/failure\?message=#{reason}&strategy=siwe})
    expect(UserAssociatedAccount.where(provider_name: "siwe")).to be_empty
  end

  def stub_rpc(chain_id:, valid: true)
    stub_request(:post, rpc_url).to_return do |request|
      body = JSON.parse(request.body)
      result =
        case body["method"]
        when "eth_chainId"
          "0x#{chain_id.to_s(16)}"
        when "eth_call"
          # Only the signature check is a call without a contract address.
          body["params"][0]["to"] ? "0x" : "0x0#{valid ? 1 : 0}"
        end
      { status: 200, body: { jsonrpc: "2.0", id: 1, result: result }.to_json }
    end
  end

  it "signs an existing member in to the same account" do
    user = Fabricate(:user)
    UserAssociatedAccount.create!(
      provider_name: "siwe",
      provider_uid: address,
      user: user,
      last_used: 1.year.ago,
    )

    message = fetch_message
    callback(message, sign(message))

    expect(response).to redirect_to("/")
    expect(session[:current_user_id]).to eq(user.id)
    expect(user.reload.custom_fields["wallet_address"]).to eq(wallet)
  end

  it "offers sign-up for an unknown wallet, whatever the case of the address" do
    message = fetch_message(account: wallet)
    expect(message).to include(address)
    callback(message, sign(message))

    expect(response).to redirect_to("/")
    expect(UserAssociatedAccount.find_by(provider_name: "siwe").provider_uid).to eq(address)
  end

  describe "a whole account" do
    def confirm_email(user)
      email_token = Fabricate(:email_token, user: user, email: user.email, scope: EmailToken.scopes[:signup])
      get "/session/hp.json"
      trap = response.parsed_body
      put "/u/activate-account/#{email_token.token}",
          params: {
            password_confirmation: trap["value"],
            challenge: trap["challenge"].reverse,
          }
    end

    def sign_in_with_wallet(session = self)
      message = fetch_message(session)
      callback(message, sign(message), session)
    end

    it "can be made with a wallet, which stays linked after the email is confirmed" do
      sign_in_with_wallet
      get "/session/hp.json"
      trap = response.parsed_body
      post "/u.json",
           params: {
             username: "newmember",
             email: "newmember@example.com",
             password_confirmation: trap["value"],
             challenge: trap["challenge"].reverse,
           }
      expect(response.parsed_body["success"]).to eq(true)
      user = User.find_by(username: "newmember")
      expect(user.active).to eq(false)
      expect(user.custom_fields["wallet_address"]).to eq(wallet)

      confirm_email(user)
      expect(user.reload.active).to eq(true)

      other = browser
      sign_in_with_wallet(other)
      other.get "/session/current.json"
      expect(other.response.parsed_body["current_user"]["id"]).to eq(user.id)
    end

    it "can get a wallet in the preferences, and lose it again" do
      user = Fabricate(:user)
      sign_in(user)
      post "/auth/siwe?reconnect=true"
      expect(response.location).to include("/discourse-siwe/auth")
      sign_in_with_wallet
      expect(response.location).to include("/associate/")
      post "#{URI(response.location).path}.json"
      expect(response.status).to eq(200)
      expect(DiscourseSiwe::MemberAddresses.linked).to eq(user.id => wallet)
      expect(user.reload.custom_fields["wallet_address"]).to eq(wallet)

      post "/u/#{user.username}/preferences/revoke-account.json", params: { provider_name: "siwe" }
      expect(response.status).to eq(200)
      expect(DiscourseSiwe::MemberAddresses.linked).to be_empty
    end
  end

  describe "the signed message" do
    {
      "chain" => ["Chain ID: 1", "Chain ID: 5"],
      "statement" => ["Sign in with Ethereum", "Another statement"],
      "URI" => ["URI: http", "URI: https"],
      "lifetime" => [/Expiration Time: \d+/, "Expiration Time: 9999"],
    }.each do |part, (from, to)|
      it "is refused with another #{part}, though correctly signed" do
        message = fetch_message
        changed = message.sub(from, to)
        expect(changed).not_to eq(message)
        callback(changed, sign(changed))
        expect_failure("invalid_message")
      end
    end

    it "is refused after it expired" do
      message = fetch_message
      signature = sign(message)
      freeze_time 6.minutes.from_now
      callback(message, signature)
      expect_failure("expired_message")
    end

    it "is kept on the server for five minutes" do
      nonce = fetch_message[/Nonce: (\w+)/, 1]
      expect(Discourse.redis.ttl("siwe-message:#{nonce}")).to be_between(1, 300)
    end

    it "is refused from another browser" do
      message = fetch_message
      other = browser
      fetch_message(other)
      callback(message, sign(message), other)
      expect(other.response.location).to include("invalid_message")
    end

    it "works once, also with the old cookies" do
      message = fetch_message
      signature = sign(message)
      old_cookies = cookies.to_hash
      callback(message, signature)
      expect(response).to redirect_to("/")

      old_cookies.each { |name, value| cookies[name] = value }
      callback(message, signature)
      expect(response.location).to include("invalid_nonce")
    end

    it "is given to one of several simultaneous requests" do
      nonce = fetch_message[/Nonce: (\w+)/, 1]
      taken = Array.new(8) { Thread.new { DiscourseSiwe::IssuedMessage.take(nonce) } }.map(&:value)
      expect(taken.compact.size).to eq(1)
    end
  end

  describe "malformed input" do
    it "fails cleanly without a message request" do
      callback("hello", "0x")
      expect_failure("invalid_nonce")
    end

    it "fails cleanly without parameters" do
      fetch_message
      post "/auth/siwe/callback"
      expect_failure("invalid_message")
    end

    it "fails cleanly with a text that is no message" do
      fetch_message
      callback("hello", "0x")
      expect_failure("invalid_message")
    end

    it "fails cleanly with nested parameters" do
      fetch_message
      post "/auth/siwe/callback", params: { eth_message: { a: "b" }, eth_signature: ["c"] }
      expect_failure("invalid_message")
    end

    it "fails cleanly with bytes that are no text" do
      fetch_message
      post "/auth/siwe/callback", params: "eth_message=%FF&eth_signature=%FF"
      expect_failure("invalid_message")
    end

    ["", "0x", "0x1", "hello", "0x#{"0" * 130}", "0x#{"f" * 130}"].each do |signature|
      it "fails cleanly with the signature #{signature.first(8).inspect} (#{signature.size})" do
        callback(fetch_message, signature)
        expect_failure("invalid_signature")
      end
    end
  end

  describe "contract wallets" do
    let(:signature) { "0x#{"ab" * 80}" }

    before { SiteSetting.siwe_ethereum_rpc_url = rpc_url }

    it "are accepted on the configured chain" do
      stub_rpc(chain_id: 1)
      callback(fetch_message, signature)
      expect(response).to redirect_to("/")
    end

    it "are refused when the message names another chain" do
      stub_rpc(chain_id: 1)
      callback(fetch_message(chain_id: 10), signature)
      expect_failure("invalid_signature")
    end

    it "are refused when the contract does not accept the signature" do
      stub_rpc(chain_id: 1, valid: false)
      callback(fetch_message, signature)
      expect_failure("invalid_signature")
    end

    it "are refused when the chain cannot be read" do
      stub_request(:post, rpc_url).to_return(status: 500)
      callback(fetch_message, signature)
      expect_failure("invalid_signature")
    end
  end

  it "accepts an ordinary wallet on any chain, without the RPC" do
    message = fetch_message(chain_id: 10)
    callback(message, sign(message))
    expect(response).to redirect_to("/")
  end

  it "refuses the zero address" do
    fetch_message(account: "0x#{"0" * 40}")
    expect(response.status).to eq(400)
  end

  describe "malformed message requests" do
    {
      "a list as the address" => { eth_account: ["0x#{"1" * 40}"], chain_id: 1 },
      "a nested address" => { eth_account: { x: 1 }, chain_id: 1 },
      "a list as the chain" => { eth_account: "0x#{"1" * 40}", chain_id: [1] },
      "a nested chain" => { eth_account: "0x#{"1" * 40}", chain_id: { x: 1 } },
      "nothing" => {},
    }.each do |what, params|
      it "are refused with #{what}" do
        get "/discourse-siwe/message.json", params: params
        expect(response.status).to eq(400)
      end
    end
  end

  describe "rate limits" do
    before { RateLimiter.enable }

    it "limits messages" do
      30.times { fetch_message }
      expect(response.status).to eq(200)
      fetch_message
      expect(response.status).to eq(429)
    end

    it "limits callbacks" do
      30.times { callback("hello", "0x") }
      expect_failure("invalid_nonce")
      callback("hello", "0x")
      expect_failure("rate_limited")
    end
  end

  describe "ENS names" do
    before do
      SiteSetting.siwe_ethereum_rpc_url = rpc_url
      stub_request(:head, %r{\Ahttps://metadata\.ens\.domains/}).to_return(status: 404)
    end

    # Every lookup answers with this name, and every address with the wallet.
    def stub_ens(name)
      padded = name.unpack1("H*").ljust(64, "0")
      stub_request(:post, rpc_url).to_return do |request|
        data = JSON.parse(request.body)["params"][0]["data"]
        result =
          if data.start_with?("0x#{DiscourseSiwe::EnsResolver::REVERSE_NAME_SELECTOR}")
            "0x#{"20".rjust(64, "0")}#{name.bytesize.to_s(16).rjust(64, "0")}#{padded}"
          else
            "0x#{wallet.delete_prefix("0x").rjust(64, "0")}"
          end
        { status: 200, body: { jsonrpc: "2.0", id: 1, result: result }.to_json }
      end
    end

    def shown_name
      message = fetch_message
      callback(message, sign(message))
      UserAssociatedAccount.find_by(provider_uid: address).info["name"]
    end

    it "are shown when normalised" do
      stub_ens("example.eth")
      expect(shown_name).to eq("example.eth")
    end

    it "are replaced by the address otherwise" do
      stub_ens("Example.eth")
      expect(shown_name).to eq(address)
    end
  end

  describe "choosing the shown identity" do
    fab!(:user)

    before do
      user.custom_fields["wallet_address"] = wallet
      user.custom_fields["ens_name"] = "Example.eth"
      user.save_custom_fields
      sign_in(user)
    end

    def choose(identity)
      post "/discourse-siwe/update-identity.json", params: { preferred_identity: identity }
      response.status
    end

    it "needs a linked wallet and a normalised name" do
      expect(choose("wallet")).to eq(400)

      UserAssociatedAccount.create!(
        provider_name: "siwe",
        provider_uid: address,
        user: user,
        last_used: Time.zone.now,
      )
      expect(choose("ens")).to eq(400)
      expect(choose("wallet")).to eq(200)
      expect(user.reload.name).to start_with(wallet.first(6))
    end
  end

  it "keeps the RPC URL secret" do
    expect(SiteSetting.secret_settings).to include(:siwe_ethereum_rpc_url)
  end
end

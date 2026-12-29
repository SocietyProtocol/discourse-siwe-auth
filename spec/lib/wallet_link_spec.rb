# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Group access and the linked wallet" do
  fab!(:user)
  fab!(:other_user, :user)
  fab!(:group) { Fabricate(:group, name: "holders") }

  let(:authenticator) { SiweAuthenticator.new }
  let(:address) { Eth::Key.new.address.to_s }
  let(:other_address) { Eth::Key.new.address.to_s }
  # Lowercase addresses that hold badge 1.
  let(:holders) { [address.downcase] }

  before do
    SiteSetting.discourse_siwe_enabled = true
    SiteSetting.siwe_society_enabled = false
    SiteSetting.siwe_group_badge_mapping = "1:holders"
    SiteSetting.siwe_group_sync_mode = "enforce"
    DiscourseSiwe::GroupSyncRunner.stubs(:ownership).returns(
      lambda do |addresses, ids|
        addresses.to_h { |a| [a, ids.to_h { |id| [id, holders.include?(a) ? 1 : 0] }] }
      end,
    )
  end

  def auth(uid, name: uid)
    OmniAuth::AuthHash.new(provider: "siwe", uid: uid, info: { name: name, nickname: name }, extra: {})
  end

  def connect(account, uid, **options)
    authenticator.after_authenticate(auth(uid, **options), existing_account: account)
  end

  def sync(mode = "enforce")
    DiscourseSiwe::GroupSyncRunner.run(mode: mode)
  end

  def member?(account)
    group.group_users.exists?(user_id: account.id)
  end

  it "gives access to the holder" do
    connect(user, address)
    sync
    expect(member?(user)).to eq(true)
  end

  it "ends when the wallet is disconnected" do
    connect(user, address)
    sync
    authenticator.revoke(user)
    expect(member?(user)).to eq(false)
    sync
    expect(member?(user)).to eq(false)
  end

  it "moves with the wallet to another account" do
    connect(user, address)
    sync
    connect(other_user, address)
    expect(member?(user)).to eq(false)
    sync
    expect(member?(user)).to eq(false)
    expect(member?(other_user)).to eq(true)
  end

  it "ends when the member connects another wallet" do
    connect(user, address)
    sync
    authenticator.revoke(user)
    connect(user, other_address)
    sync
    expect(member?(user)).to eq(false)
    expect(user.reload.custom_fields["wallet_address"]).to eq(other_address.downcase)
  end

  it "does not carry the names of the old wallet over to the new one" do
    connect(user, address, name: "example.eth")
    user.update!(name: "example.eth")
    authenticator.revoke(user)
    connect(user, other_address)
    user.reload
    expect(user.custom_fields["ens_name"]).to be_blank
    expect(user.name).to start_with(other_address.downcase.first(6))
  end

  it "replaces a stored name that is not normalised at the next sign-in" do
    connect(user, address)
    user.custom_fields["ens_name"] = "Example.eth"
    user.custom_fields["preferred_identity"] = "ens"
    user.save_custom_fields
    user.update!(name: "Example.eth")

    authenticator.after_authenticate(auth(address))
    user.reload
    expect(user.custom_fields["ens_name"]).to be_blank
    expect(user.name).to start_with(address.downcase.first(6))
  end

  describe "wallet fields stored earlier" do
    before do
      user.custom_fields["wallet_address"] = address.downcase
      user.save_custom_fields
      group.add(user)
    end

    it "give nothing without a link, and the next sync removes the member" do
      sync
      expect(member?(user)).to eq(false)
    end

    it "are removed without the chain being readable" do
      connect(other_user, other_address)
      DiscourseSiwe::GroupSyncRunner.stubs(:ownership).returns(
        ->(*) { raise DiscourseSiwe::BadgeOwnership::SourceError, "down" },
      )
      expect(sync[:status]).to eq(:source_error)
      expect(member?(user)).to eq(false)
    end

    it "are corrected to the wallet that is linked" do
      UserAssociatedAccount.create!(
        provider_name: "siwe",
        provider_uid: other_address,
        user: user,
        last_used: Time.zone.now,
      )
      sync
      expect(member?(user)).to eq(false)
      expect(user.reload.custom_fields["wallet_address"]).to eq(other_address.downcase)
    end

    it "are only reported in log mode" do
      SiteSetting.siwe_group_sync_mode = "log"
      expect(sync("log")[:unlinked]).to eq("holders" => [user.username])
      expect(member?(user)).to eq(true)
    end

    it "leave staff and exempt members in place" do
      SiteSetting.siwe_group_sync_exempt_usernames = user.username
      sync
      expect(member?(user)).to eq(true)
    end
  end

  it "leaves members who never had a wallet alone" do
    group.add(other_user)
    connect(user, address)
    sync
    expect(member?(other_user)).to eq(true)
  end
end

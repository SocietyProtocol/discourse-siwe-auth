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

  # Postgres dates a new member by the start of the transaction, and an example
  # is one transaction, so the real time is set here.
  def add_by_hand(account)
    group.add(account)
    group.group_users.find_by(user_id: account.id).update!(created_at: Time.zone.now)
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

  describe "a member whom staff add by hand after the wallet is gone" do
    before do
      connect(user, address)
      sync
      authenticator.revoke(user)
      add_by_hand(user)
    end

    it "stays through later syncs" do
      3.times { expect(sync[:unlinked]).to eq({}) }
      expect(sync("log")[:unlinked]).to eq({})
      expect(member?(user)).to eq(true)
    end

    it "is judged by the badges again once a wallet is linked" do
      connect(user, other_address)
      expect(member?(user)).to eq(true)
      sync
      expect(member?(user)).to eq(true)
      sync
      expect(member?(user)).to eq(false)
    end

    it "is removed when the same wallet is linked and disconnected again" do
      connect(user, address)
      sync
      authenticator.revoke(User.find(user.id))
      expect(member?(user)).to eq(false)
    end
  end

  it "ends at the next enforced sync when the wallet was disconnected in log mode" do
    connect(user, address)
    sync
    SiteSetting.siwe_group_sync_mode = "log"
    authenticator.revoke(user)
    expect(member?(user)).to eq(true)
    expect(sync("log")[:unlinked]).to eq("holders" => [user.username])

    sync
    expect(member?(user)).to eq(false)
  end

  it "ends at the next sync when an exempt member without a wallet is no longer exempt" do
    connect(user, address)
    sync
    SiteSetting.siwe_group_sync_exempt_usernames = user.username
    authenticator.revoke(user)
    sync
    expect(member?(user)).to eq(true)

    SiteSetting.siwe_group_sync_exempt_usernames = ""
    sync
    expect(member?(user)).to eq(false)
  end

  it "is not given when the wallet is disconnected while the chain is read" do
    connect(user, address)
    DiscourseSiwe::GroupSyncRunner.stubs(:ownership).returns(
      lambda do |addresses, ids|
        authenticator.revoke(User.find(user.id))
        addresses.to_h { |a| [a, ids.to_h { |id| [id, 1] }] }
      end,
    )
    DiscourseSiwe::GroupSyncRunner.run(mode: "enforce", user_ids: [user.id], add_only: true)
    expect(member?(user)).to eq(false)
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

    it "remove the member once: staff can add them again" do
      sync
      add_by_hand(user)
      3.times { sync }
      expect(member?(user)).to eq(true)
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

    it "take the names of the old wallet with them when corrected" do
      user.custom_fields.merge!(
        "ens_name" => "example.eth",
        "society_name" => "Example Outpost",
        "society_badge_id" => "7",
        "preferred_identity" => "society",
      )
      user.save_custom_fields
      user.update!(name: "Example Outpost")
      UserAssociatedAccount.create!(
        provider_name: "siwe",
        provider_uid: other_address,
        user: user,
        last_used: Time.zone.now,
      )

      sync("log")
      expect(user.reload.name).to eq("Example Outpost")

      sync
      stored = User.find(user.id)
      fields = stored.custom_fields.slice(*DiscourseSiwe::IdentityStore::FIELDS)
      expect(fields).to eq("wallet_address" => other_address.downcase)
      expect(stored.name).to start_with(other_address.downcase.first(6))
    end

    it "do not change a display name the member chose" do
      user.update!(name: "Chosen Name")
      connect(user, other_address)
      expect(user.reload.name).to eq("Chosen Name")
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

  describe "mirrored badges" do
    fab!(:badge)

    before do
      DiscourseSiwe::BadgeMirrorRunner::RecordStore.new.save_record(
        token_id: 1, badge_id: badge.id, name_chain: badge.name, backfilled: true,
      )
      DiscourseSiwe::BadgeMirrorRunner.stubs(:catalog_source).returns(nil)
    end

    def mirror(times = 1)
      times.times { DiscourseSiwe::BadgeMirrorRunner.run(mode: "enforce") }
    end

    def badge_holders
      UserBadge.where(badge_id: badge.id).pluck(:user_id)
    end

    it "move with the wallet to another account" do
      connect(user, address)
      mirror
      expect(badge_holders).to eq([user.id])

      connect(other_user, address)
      mirror(2)
      expect(badge_holders).to eq([other_user.id])
    end

    it "end when the wallet is disconnected, also without a stored address" do
      connect(user, address)
      mirror
      UserCustomField.where(user_id: user.id, name: "wallet_address").delete_all

      authenticator.revoke(User.find(user.id))
      mirror(2)
      expect(badge_holders).to be_empty
    end

    it "stay with members who never had a wallet" do
      BadgeGranter.grant(badge, other_user)
      connect(user, address)
      mirror(3)
      expect(badge_holders).to contain_exactly(user.id, other_user.id)
    end
  end

  it "leaves members who never had a wallet alone" do
    group.add(other_user)
    connect(user, address)
    sync
    expect(member?(other_user)).to eq(true)
  end
end

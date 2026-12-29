# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Accounts without an email address" do
  let(:key) { Eth::Key.new }
  let(:address) { key.address.to_s }
  let(:wallet) { address.downcase }
  let(:placeholder) { "#{wallet}@wallet.invalid" }

  before do
    SiteSetting.discourse_siwe_enabled = true
    SiteSetting.siwe_society_enabled = false
    SiteSetting.siwe_no_email = true
    SiteSetting.enable_local_logins = false
    Jobs.run_immediately!
  end

  def sign_in_with(key)
    get "/discourse-siwe/message.json", params: { eth_account: key.address.to_s, chain_id: 1 }
    message = response.parsed_body["message"]
    post "/auth/siwe/callback",
         params: {
           eth_message: message.gsub("\n", "\r\n"),
           eth_signature: "0x#{key.personal_sign(message).delete_prefix("0x")}",
         }
    JSON.parse(cookies["authentication_data"]) if cookies["authentication_data"].present?
  end

  def register(params)
    get "/session/hp.json"
    proof = response.parsed_body
    post "/u.json",
         params: {
           password_confirmation: proof["value"],
           challenge: proof["challenge"].reverse,
         }.merge(params)
    response.parsed_body
  end

  def linked_user
    UserAssociatedAccount.find_by(provider_name: "siwe", provider_uid: address)&.user
  end

  it "is off by default" do
    expect(SiteSetting.defaults[:siwe_no_email]).to eq(false)

    SiteSetting.siwe_no_email = false
    expect(sign_in_with(key)).to include("email" => nil, "email_valid" => false)
  end

  it "creates an active, signed-in account that can post at once, without a mail" do
    data = sign_in_with(key)
    expect(data).to include(
      "email" => placeholder,
      "email_valid" => true,
      "can_edit_username" => true,
      "username" => address.first(20),
      "name" => address,
    )

    result = register(email: data["email"], username: "newcomer", name: data["name"])
    expect(result).to include("success" => true, "active" => true)
    expect(linked_user).to have_attributes(username: "newcomer", active: true, email: placeholder)
    expect(linked_user.email_confirmed?).to eq(true)

    get "/session/current.json"
    expect(response.parsed_body.dig("current_user", "username")).to eq("newcomer")
    Group.refresh_automatic_groups!
    post "/posts.json",
         params: {
           title: "A topic by somebody without an address",
           raw: "This is the text of the first topic.",
           typing_duration_msecs: 10_000,
           composer_open_duration_msecs: 10_000,
         }
    expect(response.status).to eq(200)
    expect(response.parsed_body["topic_id"]).to be_present
    expect(ActionMailer::Base.deliveries).to be_empty
  end

  it "does not let the browser choose the address" do
    user = Fabricate(:user)
    data = sign_in_with(key)

    ["me@example.com", user.email, "x#{data["email"]}", "#{"0x" + "1" * 40}@wallet.invalid"].each do |email|
      expect(register(email: email, username: "newcomer")).to include("success" => false)
    end
    expect(User.exists?(username: "newcomer")).to eq(false)
    expect(linked_user).to eq(nil)
  end

  it "does not create an account for somebody who has not signed in with a wallet" do
    register(email: placeholder, username: "newcomer")
    expect(response.status).to eq(403)
  end

  # The address is public, so somebody may have typed it before.
  describe "when an account already has the placeholder of the wallet" do
    def expect_a_new_account(other)
      data = sign_in_with(key)
      expect(data["email"]).to match(/\A#{wallet}-\h{16}@wallet\.invalid\z/)
      expect(data).not_to have_key("authenticated")
      expect(register(email: data["email"], username: "newcomer")).to include("active" => true)
      expect(linked_user.id).not_to eq(other.id)
      expect(linked_user.username).to eq("newcomer")
      expect(other.user_associated_accounts).to be_empty
    end

    it "leaves an active account alone" do
      expect_a_new_account(Fabricate(:user, email: placeholder))
    end

    it "leaves an account that was never activated alone" do
      other = Fabricate(:user, email: placeholder, active: false)
      expect_a_new_account(other)
      expect(other.reload.active).to eq(false)
    end

    it "leaves a staged account alone" do
      other = Fabricate(:user, email: placeholder, staged: true)
      expect_a_new_account(other)
      expect(other.reload.staged).to eq(true)
    end

    it "leaves an account alone that has it as a second address" do
      other = Fabricate(:user)
      Fabricate(:secondary_email, user: other, email: placeholder)
      expect_a_new_account(other)
    end

    it "is not blocked by an alias of it" do
      expect_a_new_account(Fabricate(:user, email: "#{wallet}+1@wallet.invalid"))
    end

    it "makes a new account for a wallet whose old account was cut off" do
      data = sign_in_with(key)
      register(email: data["email"], username: "first_account")
      first = linked_user
      SiweAuthenticator.new.revoke(first)
      delete "/session/first_account.json"
      cookies.delete("authentication_data")
      expect_a_new_account(first)
    end
  end

  describe "an existing account" do
    fab!(:user)

    before do
      UserAssociatedAccount.create!(
        provider_name: "siwe",
        provider_uid: address,
        user: user,
        last_used: Time.zone.now,
      )
    end

    it "signs in as before and keeps its address" do
      email = user.email
      expect(sign_in_with(key)).to include("authenticated" => true)
      expect(user.reload).to have_attributes(email: email, active: true)
      expect(User.where(username: user.username).count).to eq(1)
    end

    it "is not activated again after staff deactivated it" do
      user.update!(email: placeholder)
      user.deactivate(Fabricate(:admin))
      expect(sign_in_with(key)).to include("authenticated" => false, "awaiting_activation" => true)
      expect(user.reload.active).to eq(false)
    end
  end

  it "keeps a wallet out that staff blocked together with its account" do
    data = sign_in_with(key)
    register(email: data["email"], username: "spammer")
    UserDestroyer.new(Fabricate(:admin)).destroy(linked_user, block_email: true)
    cookies.delete("_t")
    cookies.delete("authentication_data")

    data = sign_in_with(key)
    expect(register(email: data["email"], username: "spammer2")).to include("success" => false)
    expect(linked_user).to eq(nil)
  end

  it "makes the wallet of a configured developer address an admin" do
    Rails.configuration.stubs(:developer_emails).returns([placeholder])
    data = sign_in_with(key)
    register(email: data["email"], username: "first_admin")
    expect(linked_user.admin).to eq(true)
  end

  it "lets a new person accept an invite link" do
    SiteSetting.invite_only = true
    invite = Fabricate(:invite, email: nil, emailed_status: Invite.emailed_status_types[:not_required])
    server_session_origin = "/invites/#{invite.invite_key}"
    cookies[:destination_url] = server_session_origin
    data = sign_in_with(key)
    expect(data["email"]).to eq(placeholder)

    put "/invites/show/#{invite.invite_key}.json",
        params: {
          email: data["email"],
          username: "invited_person",
        }
    expect(response.status).to eq(200)
    expect(linked_user).to have_attributes(username: "invited_person", active: true)
    expect(ActionMailer::Base.deliveries).to be_empty
  end

  # The way back for a member who lost the wallet, with the existing admin pages.
  describe "a new wallet for an existing account" do
    fab!(:admin)
    fab!(:member) { Fabricate(:user, refresh_auto_groups: true) }
    let(:old_key) { Eth::Key.new }

    before do
      UserAssociatedAccount.create!(
        provider_name: "siwe",
        provider_uid: old_key.address.to_s,
        user: member,
        last_used: Time.zone.now,
      )
    end

    it "is attached by an admin: remove the old login, then merge the new account" do
      post_by_member = Fabricate(:post, user: member)
      # The member shows control of the new wallet by signing in with it.
      data = sign_in_with(key)
      register(email: data["email"], username: "temporary")
      temporary = linked_user

      sign_in(admin)
      put "/admin/users/#{member.id}/delete_associated_accounts.json"
      expect(response.status).to eq(200)
      post "/admin/users/#{member.id}/log_out.json"
      expect(response.status).to eq(200)
      post "/admin/users/#{temporary.id}/merge.json", params: { target_username: member.username }
      expect(response.status).to eq(200)

      expect(linked_user).to eq(member)
      expect(User.exists?(temporary.id)).to eq(false)
      expect(post_by_member.reload.user).to eq(member)

      sign_out
      cookies.delete("authentication_data")
      expect(sign_in_with(key)).to include("authenticated" => true)
      expect(member.reload.custom_fields["wallet_address"]).to eq(wallet)

      cookies.delete("authentication_data")
      expect(sign_in_with(old_key)).not_to have_key("authenticated")
    end

    it "is refused to a moderator" do
      sign_in(Fabricate(:moderator))
      put "/admin/users/#{member.id}/delete_associated_accounts.json"
      expect(response.status).to eq(403)
      post "/admin/users/#{Fabricate(:user).id}/merge.json",
           params: {
             target_username: member.username,
           }
      expect(response.status).to eq(403)
      expect(member.user_associated_accounts.count).to eq(1)
    end
  end
end

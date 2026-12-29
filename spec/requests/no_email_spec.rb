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

  # A signed-in member proves a wallet; opening the returned link connects it.
  def prepare_connecting(key)
    post "/auth/siwe", params: { reconnect: true }
    sign_in_with(key)
    expect(response.location).to include("/associate/")
    URI(response.location).path
  end

  def linked_user
    UserAssociatedAccount.find_by(provider_name: "siwe", provider_uid: address)&.user
  end

  # As accounts from before this plugin version may have it: today nobody can enter it.
  def entered_before(user, email)
    user.primary_email.update_columns(email: email, normalized_email: UserEmail.normalize(email))
    user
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

  # Else a stranger could hold the address of somebody else's wallet.
  describe "a placeholder that a person enters" do
    before do
      SiteSetting.siwe_no_email = false
      SiteSetting.enable_local_logins = true
      SiteSetting.hide_email_address_taken = false
    end

    ["%s@wallet.invalid", " %s+1@Wallet.INVALID "].each do |form|
      it "is refused at sign-up: #{form.inspect}" do
        result = register(email: format(form, wallet), username: "stranger", password: SecureRandom.hex)
        expect(result).to include("success" => false)
        expect(result["errors"]["email"]).to eq([I18n.t("user.email.not_allowed")])
        expect(User.exists?(username: "stranger")).to eq(false)
      end
    end

    it "is refused at sign-up with another wallet" do
      sign_in_with(Eth::Key.new)
      expect(register(email: placeholder, username: "stranger")).to include("success" => false)

      SiteSetting.siwe_no_email = true
      sign_in_with(Eth::Key.new)
      expect(register(email: placeholder, username: "stranger")).to include("success" => false)
      expect(User.exists?(username: "stranger")).to eq(false)
    end

    it "is refused with an invite link" do
      SiteSetting.enable_local_logins_via_email = false
      invite = Fabricate(:invite, email: nil, emailed_status: Invite.emailed_status_types[:not_required])
      put "/invites/show/#{invite.invite_key}.json",
          params: {
            email: placeholder,
            username: "stranger",
            password: SecureRandom.hex,
          }
      expect(response.status).to eq(412)
      expect(User.exists?(username: "stranger")).to eq(false)
    end

    it "is refused as a new address of an account and in an invite" do
      admin = Fabricate(:admin)
      sign_in(admin)
      put "/u/#{admin.username}/preferences/email.json", params: { email: placeholder }
      expect(response.status).to eq(422)
      expect(EmailChangeRequest.count).to eq(0)

      post "/invites.json", params: { email: placeholder }
      expect(response.status).to eq(422)
      expect(Invite.count).to eq(0)
    end

    it "is refused to an admin who creates an account" do
      key = Fabricate(:api_key, user: Fabricate(:admin))
      post "/u.json",
           params: { email: placeholder, username: "stranger", password: SecureRandom.hex, active: true },
           headers: { HTTP_API_KEY: key.key }
      expect(response.parsed_body).to include("success" => false)
    end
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
      expect_a_new_account(entered_before(Fabricate(:user), placeholder))
    end

    it "leaves an account that was never activated alone" do
      other = entered_before(Fabricate(:user, active: false), placeholder)
      expect_a_new_account(other)
      expect(other.reload.active).to eq(false)
    end

    it "leaves a staged account alone" do
      other = entered_before(Fabricate(:user, staged: true), placeholder)
      expect_a_new_account(other)
      expect(other.reload.staged).to eq(true)
    end

    it "leaves an account alone that has it as a second address" do
      other = Fabricate(:user)
      Fabricate(:secondary_email, user: other).update_columns(
        email: placeholder,
        normalized_email: placeholder,
      )
      expect_a_new_account(other)
    end

    it "is not blocked by an alias of it" do
      expect_a_new_account(entered_before(Fabricate(:user), "#{wallet}+1@wallet.invalid"))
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
      entered_before(user, placeholder)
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

  describe "the README command for the first admin" do
    let(:command) do
      File.read(File.expand_path("../../README.md", __dir__))[/rails runner '(User\.joins.*)'$/, 1].sub("0x…", wallet)
    end

    it "makes the owner of the wallet an admin, not somebody who holds its placeholder" do
      stranger = entered_before(Fabricate(:user), placeholder)
      register(email: sign_in_with(key)["email"], username: "first_admin")

      eval(command) # rubocop:disable Security/Eval
      expect(linked_user).to have_attributes(username: "first_admin", admin: true)
      expect(stranger.reload.admin).to eq(false)
    end

    it "fails for a wallet that has no account" do
      sign_in_with(key)
      expect { eval(command) }.to raise_error(ActiveRecord::RecordNotFound) # rubocop:disable Security/Eval
    end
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

  # The way back for a member who lost the wallet.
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

    def suspend(user)
      put "/admin/users/#{user.id}/suspend.json",
          params: {
            suspend_until: 1.day.from_now,
            reason: "lost wallet",
          }
      expect(response.status).to eq(200)
    end

    def change_wallet(wallet = address)
      sign_in(admin)
      put "/discourse-siwe/admin/users/#{member.id}/wallet.json", params: { wallet: wallet }
      response.status
    end

    # Somebody else at another computer.
    def start_afresh
      reset!
      host!(Discourse.current_hostname)
    end

    describe "with the field on the admin page" do
      before { entered_before(member, "#{old_key.address.to_s.downcase}@wallet.invalid") }

      it "moves the account to the new wallet and its placeholder" do
        expect(change_wallet).to eq(200)
        expect(member.reload.emails).to eq([placeholder])

        start_afresh
        expect(sign_in_with(key)).to include("authenticated" => true)
        start_afresh
        data = sign_in_with(old_key)
        expect(register(email: data["email"], username: "somebody_new")).to include("active" => true)
        expect(member.user_associated_accounts.pluck(:provider_uid)).to eq([address])
      end

      it "does not lose the new wallet to a sign-up form that is still open" do
        data = sign_in_with(key)
        DiscourseSiwe::WalletChange.call(member, address, actor: admin)
        # Discourse answers a taken address as it answers a new one, so look at what is stored.
        register(email: data["email"], username: "newcomer")
        expect(User.exists?(username: "newcomer")).to eq(false)
        expect(linked_user).to eq(member)
        expect(sign_in_with(key)).to include("authenticated" => true)
      end

      it "works after the member signed up again with the new wallet" do
        register(email: sign_in_with(key)["email"], username: "temporary")
        temporary = linked_user
        expect(change_wallet).to eq(422)
        expect(response.parsed_body["errors"].first).to include("temporary")

        put "/admin/users/#{temporary.id}/delete_associated_accounts.json"
        expect(change_wallet).to eq(200)
        expect(member.reload.email).to match(/\A#{wallet}-\h{16}@wallet\.invalid\z/)
        start_afresh
        expect(sign_in_with(key)).to include("authenticated" => true)
        expect(linked_user).to eq(member)
      end

      # The change sets a password that nobody knows, and no mail can replace it.
      it "keeps the member from removing the new wallet, also with local logins" do
        SiteSetting.enable_local_logins = true
        change_wallet
        sign_in(member.reload)
        post "/u/#{member.username}/preferences/revoke-account.json", params: { provider_name: "siwe" }
        expect(response.parsed_body).to include("success" => false, "message" => I18n.t("siwe.only_way_in"))
        expect(linked_user).to eq(member)

        another = Eth::Key.new
        post "#{prepare_connecting(another)}.json"
        expect(response.status).to eq(200)
        expect(member.user_associated_accounts.reload.pluck(:provider_uid)).to eq([another.address.to_s])
      end
    end

    it "can also be attached by merging accounts" do
      post_by_member = Fabricate(:post, user: member)
      # The member shows control of the new wallet by signing in with it.
      data = sign_in_with(key)
      register(email: data["email"], username: "temporary")
      temporary = linked_user

      sign_in(admin)
      suspend(member)
      put "/admin/users/#{member.id}/delete_associated_accounts.json"
      expect(response.status).to eq(200)
      post "/admin/users/#{member.id}/log_out.json"
      expect(response.status).to eq(200)
      post "/admin/users/#{temporary.id}/merge.json", params: { target_username: member.username }
      expect(response.status).to eq(200)

      get "/u/#{member.username}/emails.json"
      expect(response.parsed_body["associated_accounts"]).to eq(
        [{ "name" => "siwe", "description" => address }],
      )
      put "/admin/users/#{member.id}/unsuspend.json"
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

    it "keeps an open session from linking another wallet, because the account is suspended first" do
      sign_in(member)
      link = prepare_connecting(Eth::Key.new)

      member.update!(suspended_at: Time.zone.now, suspended_till: 1.day.from_now)
      member.user_associated_accounts.destroy_all
      post "#{link}.json"
      expect(response.status).to eq(403)
      expect(member.user_associated_accounts.reload).to be_empty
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

  describe "removing the wallet in the preferences" do
    fab!(:user)

    before do
      user.user_password&.destroy!
      user.reload
      UserAssociatedAccount.create!(provider_name: "siwe", provider_uid: address, user: user)
    end

    def remove_wallet(by: user)
      sign_in(by)
      post "/u/#{user.username}/preferences/revoke-account.json", params: { provider_name: "siwe" }
      expect(response.status).to eq(200)
      expect(response.parsed_body["message"]).to eq(I18n.t("siwe.only_way_in")) if response.parsed_body["success"] == false
      user.user_associated_accounts.reload.empty?
    end

    def add_password = user.update!(password: SecureRandom.hex)
    def add_passkey = Fabricate(:passkey_with_random_credential, user: user)

    it "is refused while nothing else opens the account" do
      expect(remove_wallet).to eq(false)
      add_password
      add_passkey
      # Without local logins, no page takes a password or a passkey.
      expect(remove_wallet).to eq(false)
      expect(remove_wallet(by: Fabricate(:admin))).to eq(false)
      SiteSetting.siwe_no_email = false
      expect(remove_wallet).to eq(false)
    end

    it "works with a password and local logins" do
      SiteSetting.enable_local_logins = true
      expect(remove_wallet).to eq(false)
      add_password
      expect(remove_wallet).to eq(true)
    end

    it "works with a passkey only while passkeys are on" do
      SiteSetting.enable_local_logins = true
      SiteSetting.enable_passkeys = false
      add_passkey
      expect(remove_wallet).to eq(false)
      SiteSetting.enable_passkeys = true
      expect(remove_wallet).to eq(true)
    end

    it "works with another login that is switched on" do
      UserAssociatedAccount.create!(provider_name: "google_oauth2", provider_uid: "1", user: user, info: { name: "x" })
      expect(remove_wallet).to eq(false)
      SiteSetting.google_oauth2_client_id = "id"
      SiteSetting.google_oauth2_client_secret = "secret"
      SiteSetting.enable_google_oauth2_logins = true
      remove_wallet
      expect(user.user_associated_accounts.pluck(:provider_name)).to eq(["google_oauth2"])
    end

    it "does not stop a member from replacing the wallet" do
      sign_in(user)
      new_key = Eth::Key.new
      post "#{prepare_connecting(new_key)}.json"
      expect(response.status).to eq(200)
      expect(user.user_associated_accounts.reload.pluck(:provider_uid)).to eq([new_key.address.to_s])
    end
  end
end

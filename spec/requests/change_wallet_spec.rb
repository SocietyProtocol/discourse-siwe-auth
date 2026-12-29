# frozen_string_literal: true

require "rails_helper"
require "rake"
require "rotp"

RSpec.describe "Changing the wallet of a member" do
  fab!(:admin)
  fab!(:moderator)
  fab!(:member) { Fabricate(:user, name: "Chosen Name") }

  let(:old_key) { Eth::Key.new }
  let(:new_key) { Eth::Key.new }
  let(:old_wallet) { old_key.address.to_s }
  let(:new_wallet) { new_key.address.to_s }
  let(:log_entry) { UserHistory.where(custom_type: "siwe_change_wallet").last }

  before do
    SiteSetting.discourse_siwe_enabled = true
    SiteSetting.siwe_society_enabled = false
    link(member, old_wallet)
  end

  def link(user, wallet, **attributes)
    UserAssociatedAccount.create!(
      provider_name: "siwe",
      provider_uid: wallet,
      user: user,
      last_used: 1.day.ago,
      **attributes,
    )
    return unless user

    user.custom_fields["wallet_address"] = wallet.downcase
    user.save_custom_fields
  end

  def browser
    open_session { |s| s.host!(Discourse.current_hostname) }
  end

  def answer_with(key, session)
    session.get "/discourse-siwe/message.json", params: { eth_account: key.address.to_s, chain_id: 1 }
    message = session.response.parsed_body["message"]
    session.post "/auth/siwe/callback",
                 params: {
                   eth_message: message,
                   eth_signature: "0x#{key.personal_sign(message).delete_prefix("0x")}",
                 }
  end

  # Signs in as the page does, and returns who is signed in then.
  def sign_in_with(key, session = browser)
    answer_with(key, session)
    who_is(session)
  end

  def who_is(session)
    session.get "/session/current.json"
    session.response.parsed_body["current_user"]["username"] if session.response.status == 200
  end

  def change(user = member, wallet = new_wallet, session: self)
    session.put "/discourse-siwe/admin/users/#{user.id}/wallet.json", params: { wallet: wallet }
  end

  def wallets(user)
    UserAssociatedAccount.where(user_id: user.id).pluck(:provider_uid)
  end

  def expect_refused(message)
    expect(response.status).to eq(422)
    expect(response.parsed_body["errors"].first).to match(message)
    expect(wallets(member)).to eq([old_wallet])
    expect(log_entry).to be_nil
  end

  describe "who may do it" do
    it "is an admin, not a moderator, a member or a visitor" do
      change
      expect(response.status).to eq(404)
      [member, moderator].each do |user|
        sign_in(user)
        change
        expect(response.status).to eq(404)
      end
      expect(wallets(member)).to eq([old_wallet])
    end

    it "shows the wallet on the admin page to admins only" do
      sign_in(moderator)
      get "/admin/users/#{member.id}.json"
      expect(response.status).to eq(200)
      expect(response.parsed_body).not_to have_key("siwe_wallet")

      sign_in(admin)
      get "/admin/users/#{member.id}.json"
      expect(response.parsed_body["siwe_wallet"]).to eq(old_wallet)
      get "/admin/users/#{admin.id}.json"
      expect(response.parsed_body).to include("siwe_wallet" => nil)
    end
  end

  describe "as an admin" do
    before { sign_in(admin) }

    it "lets the new wallet in and the old one not, and keeps account, name and posts" do
      post = Fabricate(:post, user: member)
      expect(sign_in_with(old_key)).to eq(member.username)

      expect_not_enqueued_with(job: :critical_user_email) { change }
      expect(response.status).to eq(200)
      expect(response.parsed_body["wallet"]).to eq(new_wallet)

      expect(sign_in_with(old_key)).to be_nil
      expect(sign_in_with(new_key)).to eq(member.username)
      expect(member.reload).to have_attributes(name: "Chosen Name", email: member.email)
      expect(post.reload.user_id).to eq(member.id)
      expect(ActionMailer::Base.deliveries).to be_empty
    end

    it "writes both addresses into the staff log" do
      change
      expect(log_entry).to have_attributes(
        acting_user_id: admin.id,
        target_user_id: member.id,
        previous_value: old_wallet,
        new_value: new_wallet,
      )
    end

    it "stores the address as a sign-in does, whatever its case" do
      change(member, " #{new_wallet.downcase} ")
      expect(wallets(member)).to eq([new_wallet])
      expect(member.reload.custom_fields["wallet_address"]).to eq(new_wallet.downcase)
    end

    it "gives a wallet to a member who has none" do
      UserAssociatedAccount.where(user_id: member.id).destroy_all
      change
      expect(response.status).to eq(200)
      expect(sign_in_with(new_key)).to eq(member.username)
    end

    it "refuses what is no address" do
      ["", "0x", "alice.eth", new_wallet.delete_prefix("0x"), "#{new_wallet}0", "#{new_wallet}\n0x"].each do |wallet|
        change(member, wallet)
        expect_refused(/not a wallet address/)
      end
      put "/discourse-siwe/admin/users/#{member.id}/wallet.json", params: { wallet: { a: "b" } }
      expect_refused(/not a wallet address/)
    end

    it "refuses an address with a wrong checksum" do
      change(member, "0x#{new_wallet.delete_prefix("0x").swapcase}")
      expect_refused(/typing error/)
    end

    it "refuses the zero address and the wallet it has" do
      change(member, "0x#{"0" * 40}")
      expect_refused(/zero address/)
      change(member, old_wallet.downcase)
      expect_refused(/already the wallet/)
    end

    it "refuses the wallet of another account and names it" do
      other = Fabricate(:user)
      link(other, new_wallet)
      change
      expect_refused(/belongs to #{other.username}.*Delete associated accounts/)
      expect(wallets(other)).to eq([new_wallet])
    end

    it "takes a wallet that has only begun to sign up" do
      sign_up = browser
      sign_in_with(new_key, sign_up)
      change
      expect(response.status).to eq(200)
      expect(wallets(member)).to eq([new_wallet])

      # The form is still open in that browser. It must not take the wallet back.
      sign_up.get "/session/hp.json"
      proof = sign_up.response.parsed_body
      sign_up.post "/u.json",
                   params: {
                     username: "newcomer",
                     email: "newcomer@example.com",
                     password_confirmation: proof["value"],
                     challenge: proof["challenge"].reverse,
                   }
      expect(sign_up.response.parsed_body["success"]).to eq(false)
      expect(wallets(member)).to eq([new_wallet])
    end

    it "refuses accounts that are no members" do
      [Fabricate(:bot), Fabricate(:staged)].each do |user|
        change(user)
        expect(response.status).to eq(422)
        expect(wallets(user)).to be_empty
      end
    end

    it "refuses while the server makes the old wallet an admin" do
      Developer.stubs(:configured_email?).returns(false)
      Developer.stubs(:configured_email?).with("#{old_wallet.downcase}@wallet.invalid").returns(true)
      change
      expect_refused(/DISCOURSE_DEVELOPER_EMAILS/)
    end

    it "changes nothing when a step fails" do
      StaffActionLogger.any_instance.stubs(:log_custom).raises(ActiveRecord::RecordInvalid)
      change
      expect(wallets(member)).to eq([old_wallet])
      expect(sign_in_with(old_key)).to eq(member.username)
    end

    it "replaces a placeholder address, and keeps a real one" do
      member.primary_email.update_columns(email: "#{old_wallet.downcase}@wallet.invalid")
      change
      expect(member.reload.email).to eq("#{new_wallet.downcase}@wallet.invalid")
    end

    describe "a real email address, which can set a new password" do
      before do
        SiteSetting.enable_local_logins = true
        member.primary_email.update!(email: "unknown@example.com")
        Fabricate(:secondary_email, user: member, email: "second@example.com")
      end

      it "stays when the admin says nothing about it" do
        change
        expect(User.find(member.id).emails).to contain_exactly("unknown@example.com", "second@example.com")
      end

      it "goes with the old wallet when the admin says so" do
        put "/discourse-siwe/admin/users/#{member.id}/wallet.json", params: { wallet: new_wallet, remove_email: true }
        expect(response.status).to eq(200)
        expect(User.find(member.id).emails).to eq(["#{new_wallet.downcase}@wallet.invalid"])
        %w[unknown@example.com second@example.com].each do |email|
          expect_not_enqueued_with(job: :critical_user_email) do
            browser.post "/session/forgot_password.json", params: { login: email }
          end
        end
        expect(sign_in_with(new_key)).to eq(member.username)
      end
    end

    describe "what else could open the account" do
      it "ends every session" do
        open = browser
        sign_in_with(old_key, open)
        expect(who_is(open)).to eq(member.username)
        change
        expect(who_is(open)).to be_nil
        expect(member.user_auth_tokens).to be_empty
      end

      it "ends a link that the old session had begun" do
        open = browser
        sign_in_with(old_key, open)
        open.post "/auth/siwe?reconnect=true"
        answer_with(Eth::Key.new, open)
        path = "#{URI(open.response.location).path}.json"
        expect(path).to include("/associate/")
        open.get path
        expect(open.response.status).to eq(200)

        change
        open.post path
        expect(open.response.status).to eq(403)
        sign_in_with(new_key, open) # also not for somebody who comes back in the same browser
        expect(wallets(member)).to eq([new_wallet])
      end

      it "ends a link request that is already running" do
        open = browser
        sign_in_with(old_key, open)
        open.post "/auth/siwe?reconnect=true"
        answer_with(Eth::Key.new, open)
        path = "#{URI(open.response.location).path}.json"

        # Discourse has checked the session by the time it looks for the login to connect.
        Users::AssociateAccountsController.any_instance.stubs(:ensure_logged_in).with do
          DiscourseSiwe::WalletChange.call(User.find(member.id), new_wallet, actor: admin)
          true
        end
        open.post path
        expect(open.response.status).to eq(403)
        expect(wallets(member)).to eq([new_wallet])
      end

      describe "a sign-in that waits for the second factor" do
        let(:open) { browser }
        let(:nonce) { open.response.location[/nonce=(\w+)/, 1] }

        before do
          Fabricate(:user_second_factor_totp, user: member)
          answer_with(old_key, open)
          expect(nonce).to be_present
        end

        def give_second_factor
          totp = ROTP::TOTP.new(member.user_second_factors.totps.first.data).now
          open.post "/session/2fa.json",
                    params: {
                      nonce: nonce,
                      second_factor_method: UserSecondFactor.methods[:totp],
                      second_factor_token: totp,
                    }
          path = open.response.parsed_body["callback_path"]
          open.post path, params: { second_factor_nonce: nonce }, as: :json if path
          who_is(open)
        end

        it "goes through without a change" do
          expect(give_second_factor).to eq(member.username)
        end

        it "fails after it" do
          change
          expect(give_second_factor).to be_nil
        end
      end

      it "ends app keys, passkeys, other logins, mailed links, one-time logins and the password" do
        member.update!(password: "the-old-holder-knows-it")
        user_key = Fabricate(:user_api_key, user: member)
        api_key = Fabricate(:api_key, user: member)
        others_key = Fabricate(:user_api_key, user: admin)
        passkey = Fabricate(:passkey_with_random_credential, user: member)
        UserAssociatedAccount.create!(provider_name: "github", provider_uid: "1", user: member, last_used: Time.zone.now)
        email_token = Fabricate(:email_token, user: member, scope: EmailToken.scopes[:email_login])
        one_time = JSON.parse(member.reload.one_time_password_payload)

        change
        fresh = User.find(member.id)
        expect(user_key.reload.revoked_at).to be_present
        expect(api_key.reload.revoked_at).to be_present
        expect(others_key.reload.revoked_at).to be_nil
        expect(UserSecurityKey.exists?(passkey.id)).to eq(false)
        expect(wallets(member)).to eq([new_wallet])
        expect(EmailToken.confirmable(email_token.token)).to be_nil
        expect(fresh.confirm_password?("the-old-holder-knows-it")).to eq(false)
        expect(fresh.one_time_password_payload_valid?(one_time)).to eq(false)
      end

      it "also ends one-time logins of a member without a password" do
        member.user_password&.destroy!
        one_time = JSON.parse(User.find(member.id).one_time_password_payload)
        change
        expect(User.find(member.id).one_time_password_payload_valid?(one_time)).to eq(false)
      end

      it "keeps the second factor, which opens nothing by itself" do
        Fabricate(:user_second_factor_totp, user: member)
        key = Fabricate(:user_security_key_with_random_credential, user: member)
        change
        expect(member.reload.totp_enabled?).to eq(true)
        expect(UserSecurityKey.exists?(key.id)).to eq(true)
        expect(sign_in_with(new_key)).to be_nil # asked for the second factor first
      end
    end

    describe "what came from the old wallet" do
      fab!(:group) { Fabricate(:group, name: "holders") }

      it "goes: groups, names and pictures" do
        SiteSetting.siwe_group_badge_mapping = "1:holders"
        SiteSetting.siwe_group_sync_mode = "enforce"
        group.add(member)
        picture = Fabricate(:upload, origin: "https://example.com/old.png")
        member.custom_fields.merge!(
          "ens_name" => "old.eth",
          "ens_avatar" => "https://example.com/old.png",
          "preferred_identity" => "ens",
        )
        member.save_custom_fields
        member.update!(name: "old.eth", uploaded_avatar_id: picture.id)
        member.create_user_avatar! unless member.user_avatar
        member.user_avatar.update!(custom_upload_id: picture.id)

        change
        fresh = User.find(member.id)
        expect(group.group_users.exists?(user_id: member.id)).to eq(false)
        expect(fresh.custom_fields.slice(*DiscourseSiwe::IdentityStore::FIELDS)).to eq(
          "wallet_address" => new_wallet.downcase,
        )
        expect(fresh.name).to start_with(new_wallet.downcase.first(6))
        expect(fresh.uploaded_avatar_id).to be_nil
        expect(fresh.user_avatar.custom_upload_id).to be_nil
        expect(fresh.username).to eq(member.username)
      end

      it "leaves a picture the member chose" do
        picture = Fabricate(:upload, origin: nil)
        member.update!(uploaded_avatar_id: picture.id)
        change
        expect(member.reload.uploaded_avatar_id).to eq(picture.id)
      end

      it "takes the picture of the old login with it" do
        picture = Fabricate(:upload)
        account = UserAssociatedAccount.find_by(user_id: member.id)
        account.update!(avatar_upload: picture)
        member.user_avatar || member.create_user_avatar!
        member.reload.user_avatar.pick_associated_account(account.id)
        expect(member.reload.uploaded_avatar_id).to eq(picture.id)
        change
        expect(member.reload.uploaded_avatar_id).to be_nil
      end
    end
  end

  describe "with Society names" do
    before do
      SiteSetting.siwe_society_enabled = true
      look_up(old_wallet, "Old Society")
      look_up(new_wallet, "New Society")
      Jobs.run_immediately!
      member.custom_fields.merge!(
        "society_name" => "Old Society",
        "preferred_identity" => "society",
        "society_resolved_at" => Time.now.utc.iso8601,
      )
      member.save_custom_fields
      sign_in(admin)
    end

    def look_up(wallet, name)
      profile = { badge_id: "1", name: name, avatar: "https://example.com/#{name.parameterize}.png", bio: nil } if name
      DiscourseSiwe::IdentityResolver.stubs(:resolve).with(wallet.downcase).returns(profile)
    end

    def sign_in_after_change
      change
      sign_in_with(new_key)
      User.find(member.id)
    end

    it "shows the name of the new wallet after the next sign-in" do
      member.update!(name: "Old Society")
      Jobs::DownloadAvatarFromUrl.any_instance.expects(:execute).with(
        has_entries("url" => "https://example.com/new-society.png"),
      )
      fresh = sign_in_after_change
      expect(fresh.name).to eq("New Society")
      expect(DiscourseSiwe::IdentityStore.web3_identities(fresh)[:preferred_identity]).to eq("society")
    end

    it "shows the address if the new wallet has no name" do
      member.update!(name: "Old Society")
      look_up(new_wallet, nil)
      expect(sign_in_after_change.name).to start_with(new_wallet.downcase.first(6))
    end

    it "keeps a name and a picture that the member chose" do
      picture = Fabricate(:upload, origin: nil)
      member.update!(uploaded_avatar_id: picture.id)
      Jobs::DownloadAvatarFromUrl.any_instance.expects(:execute).never
      expect(sign_in_after_change).to have_attributes(name: "Chosen Name", uploaded_avatar_id: picture.id)
    end

    it "does not store the name of the old wallet when its lookup ends after the change" do
      member.custom_fields["society_resolved_at"] = nil
      member.save_custom_fields
      DiscourseSiwe::IdentityResolver.stubs(:resolve).with do
        DiscourseSiwe::WalletChange.call(User.find(member.id), new_wallet, actor: admin)
      end.returns({ badge_id: "1", name: "Old Society", avatar: nil, bio: nil })
      Jobs::RefreshSiweIdentity.new.execute(user_id: member.id)
      fresh = User.find(member.id)
      expect(fresh.name).to eq("Chosen Name")
      expect(fresh.custom_fields["society_name"]).to be_nil
    end
  end

  describe "another admin" do
    fab!(:other_admin, :admin)
    let(:admin_key) { Eth::Key.new }

    before do
      link(other_admin, old_wallet_of_admin)
      link(admin, admin_key.address.to_s)
    end

    let(:old_wallet_of_admin) { Eth::Key.new.address.to_s }

    it "needs a session confirmed with the wallet, no mail" do
      sign_in(admin)
      change(other_admin)
      expect(response.status).to eq(403)
      expect(response.parsed_body["error_type"]).to eq("siwe_unconfirmed_session")
      expect(wallets(other_admin)).to eq([old_wallet_of_admin])

      post "/auth/siwe?confirm_session=true"
      sign_in_with(admin_key, self)
      change(other_admin)
      expect(response.status).to eq(200)
      expect(wallets(other_admin)).to eq([new_wallet])
      expect(ActionMailer::Base.deliveries).to be_empty
    end

    it "works right after signing in, and no longer after a while" do
      sign_in_with(admin_key, self)
      freeze_time 6.minutes.from_now
      change(other_admin)
      expect(response.status).to eq(403)

      sign_in_with(admin_key, self)
      change(other_admin)
      expect(response.status).to eq(200)
    end

    it "is not possible with an API key" do
      put "/discourse-siwe/admin/users/#{other_admin.id}/wallet.json",
          params: { wallet: new_wallet },
          headers: { "HTTP_API_KEY" => Fabricate(:api_key).key, "HTTP_API_USERNAME" => admin.username }
      expect(response.status).to eq(403)
      expect(wallets(other_admin)).to eq([old_wallet_of_admin])
    end
  end

  describe "the server command" do
    before do
      Rake::Task.clear
      Rake::Task.define_task(:environment)
      load File.expand_path("../../lib/tasks/siwe_wallet.rake", __dir__)
    end

    def run(*arguments)
      capture_stdout { Rake::Task["siwe:wallet:change"].invoke(*arguments) }
    end

    it "does the same for the only admin" do
      link(admin, Eth::Key.new.address.to_s)
      expect(run(admin.username, new_wallet, "keep_email")).to include(new_wallet)
      expect(sign_in_with(new_key)).to eq(admin.username)
      expect(log_entry.acting_user_id).to eq(Discourse::SYSTEM_USER_ID)
    end

    it "asks what to do with an email address before it changes anything" do
      expect { run(member.username, new_wallet) }.to raise_error(SystemExit).and output(/#{member.email}/).to_stderr
      expect(wallets(member)).to eq([old_wallet])
      Rake::Task["siwe:wallet:change"].reenable
      run(member.username, new_wallet, "remove_email")
      expect(wallets(member)).to eq([new_wallet])
      expect(User.find(member.id).email).to eq("#{new_wallet.downcase}@wallet.invalid")
    end

    it "says what is wrong and changes nothing" do
      expect { run("nobody", new_wallet) }.to raise_error(SystemExit).and output(/No account/).to_stderr
      Rake::Task["siwe:wallet:change"].reenable
      expect { run(member.username, "0x1", "keep_email") }.to raise_error(SystemExit).and output(/not a wallet address/).to_stderr
      expect(wallets(member)).to eq([old_wallet])
    end
  end
end

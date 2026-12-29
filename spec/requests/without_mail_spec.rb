# frozen_string_literal: true

require "rails_helper"

# What Discourse itself does when nobody has an address and no mail can go out,
# with the settings of the README section "Accounts without email".
RSpec.describe "A forum without email" do
  fab!(:admin) { Fabricate(:admin, refresh_auto_groups: true) }
  fab!(:member) { Fabricate(:user, refresh_auto_groups: true) }
  let(:key) { Eth::Key.new }

  before do
    SiteSetting.discourse_siwe_enabled = true
    SiteSetting.siwe_society_enabled = false
    SiteSetting.siwe_no_email = true
    SiteSetting.enable_local_logins = false
    SiteSetting.enable_local_logins_via_email = false
    SiteSetting.email_editable = false
    SiteSetting.disable_emails = "yes"
    SiteSetting.disable_digest_emails = true
    SiteSetting.new_version_emails = false
    SiteSetting.invalidate_inactive_admin_email_after_days = 0
    SiteSetting.share_links = "twitter|facebook"
    SiteSetting.gravatar_enabled = false
    SiteSetting.automatically_download_gravatars = false
    SiteSetting.allow_email_invites = false
    SiteSetting.allow_bulk_invite = false
    SiteSetting.enable_secondary_emails = false
    SiteSetting.enable_passkeys = false
    SiteSetting.send_email_messages_allowed_groups = ""
    SiteSetting.enable_staged_users = false

    [admin, member].each { |user| user.primary_email.update_columns(email: "#{user.username.downcase}@wallet.invalid") }
    link(admin, key)
    Jobs.run_immediately!
    # A mail that Discourse tries to send fails the example, as it does without SMTP.
    Mail::Message.any_instance.stubs(:deliver!).raises(Errno::ENOENT, "sendmail")
    Mail::Message.any_instance.stubs(:deliver).raises(Errno::ENOENT, "sendmail")
  end

  def link(user, key)
    UserAssociatedAccount.create!(
      provider_name: "siwe",
      provider_uid: key.address.to_s,
      user: user,
      last_used: Time.zone.now,
    )
  end

  def sign_in_with_wallet
    get "/discourse-siwe/message.json", params: { eth_account: key.address.to_s, chain_id: 1 }
    message = response.parsed_body["message"]
    post "/auth/siwe/callback",
         params: {
           eth_message: message.gsub("\n", "\r\n"),
           eth_signature: "0x#{key.personal_sign(message).delete_prefix("0x")}",
         }
  end

  describe "making somebody an admin" do
    before { sign_in(admin) }

    it "does nothing for an admin without a second factor" do
      put "/admin/users/#{member.id}/grant_admin.json", xhr: true
      expect(response.parsed_body["email_confirmation_required"]).to eq(true)
      expect(member.reload.admin).to eq(false)
    end

    it "works with a second factor" do
      factor = Fabricate(:user_second_factor_totp, user: admin)
      put "/admin/users/#{member.id}/grant_admin.json", xhr: true
      nonce = response.parsed_body["second_factor_challenge_nonce"]
      post "/session/2fa.json",
           params: {
             nonce: nonce,
             second_factor_token: ROTP::TOTP.new(factor.data).now,
             second_factor_method: UserSecondFactor.methods[:totp],
           }
      put "/admin/users/#{member.id}/grant_admin.json", params: { second_factor_nonce: nonce }
      expect(member.reload.admin).to eq(true)
    end
  end

  it "lets a member add a second factor right after signing in with the wallet" do
    sign_in_with_wallet
    post "/u/second_factors.json"
    expect(response.parsed_body).to include("success" => "OK", "totps" => [])

    post "/u/create_second_factor_totp.json"
    secret = response.parsed_body["key"].delete(" ")
    post "/u/enable_second_factor_totp.json",
         params: {
           second_factor_token: ROTP::TOTP.new(secret).now,
           name: "phone",
         }
    expect(response.status).to eq(200)
    expect(admin.reload.totp_enabled?).to eq(true)
  end

  it "confirms a session with the wallet, not with a mailed code" do
    sign_in_with_wallet
    freeze_time(10.minutes.from_now)
    get "/u/trusted-session.json"
    expect(response.parsed_body["methods"]).to include(
      "password" => false,
      "email_code" => false,
      "external_providers" => ["siwe"],
    )
    post "/u/confirm-session/email-code.json"
    expect(response.status).to eq(404)
  end

  describe "downloading a backup" do
    it "never delivers the mailed link, but a link made on the server works" do
      folder = BackupRestore::LocalBackupStore.base_directory
      FileUtils.mkdir_p(folder)
      file = File.join(folder, "no-email-spec.tar.gz")
      File.write(file, "backup")
      sign_in(admin)
      put "/admin/backups/no-email-spec.tar.gz.json"
      expect(response.status).to eq(200)

      token = EmailBackupToken.set(admin.id)
      get "/admin/backups/no-email-spec.tar.gz", params: { token: token }
      expect(response.status).to eq(200)
    ensure
      FileUtils.rm_f(file) if file
    end
  end

  it "does not open the admin login page's way in, but a link made on the server works" do
    put "/u/admin-login", params: { email: admin.email }
    expect(response.status).to eq(200)

    token = admin.email_tokens.create!(email: admin.email, scope: EmailToken.scopes[:email_login]).token
    post "/session/email-login/#{token}.json"
    expect(response.parsed_body).to include("success" => "OK")
    get "/session/current.json"
    expect(response.parsed_body.dig("current_user", "username")).to eq(admin.username)
  end

  describe "an admin who was away for more than a year" do
    before { admin.update!(last_seen_at: 2.years.ago) }

    it "keeps the account" do
      Jobs::InvalidateInactiveAdmins.new.execute({})
      expect(admin.reload.active).to eq(true)
      expect(admin.user_associated_accounts.count).to eq(1)
    end

    it "would lose the wallet and the account with the default setting" do
      SiteSetting.invalidate_inactive_admin_email_after_days = 365
      Jobs::InvalidateInactiveAdmins.new.execute({})
      expect(admin.reload.active).to eq(false)
      expect(admin.user_associated_accounts).to be_empty
    end
  end

  it "lets members delete their account and export their data" do
    sign_in(member)
    post "/export_csv/export_entity.json", params: { entity: "user_archive" }
    expect(response.status).to eq(200)
    expect(UserExport.where(user: member).count).to eq(1)
    expect(Topic.private_messages_for_user(member).count).to be >= 1

    newcomer = Fabricate(:user)
    sign_in(newcomer)
    delete "/u/#{newcomer.username}.json"
    expect(response.status).to eq(200)
    expect(User.exists?(newcomer.id)).to eq(false)
  end

  it "handles flags and new members waiting for approval" do
    post_action = PostActionCreator.spam(member, Fabricate(:post)).post_action
    expect(post_action).to be_present
    reviewable = ReviewableFlaggedPost.last
    sign_in(admin)
    put "/review/#{reviewable.id}/perform/agree_and_hide.json?version=#{reviewable.version}"
    expect(response.status).to eq(200)

    SiteSetting.must_approve_users = true
    %i[approve_user delete_user].each do |action|
      waiting = Fabricate(:user, approved: false)
      waiting.primary_email.update_columns(email: "#{action}@wallet.invalid")
      entry = ReviewableUser.needs_review!(target: waiting, created_by: Discourse.system_user, reviewable_by_moderator: true)
      result = entry.perform(admin, action, send_email: true)
      expect(result.success?).to eq(true)
    end
  end

  it "suspends a member without a mail" do
    sign_in(admin)
    put "/admin/users/#{member.id}/suspend.json",
        params: {
          suspend_until: 5.days.from_now,
          reason: "spam",
          message: "A long explanation",
        }
    expect(response.status).to eq(200)
    expect(member.reload.suspended?).to eq(true)
  end

  it "offers invite links only" do
    sign_in(admin)
    post "/invites.json", params: { email: "friend@example.com" }
    expect(Invite.where(emailed_status: [Invite.emailed_status_types[:pending], Invite.emailed_status_types[:sent]])).to be_empty

    post "/invites.json", params: { max_redemptions_allowed: 5 }
    expect(response.status).to eq(200)
    expect(response.parsed_body["link"]).to be_present
  end

  it "does not let staff write to an address, which would make an account for it" do
    sign_in(admin)
    message = {
      title: "A message to somebody without an account",
      raw: "This is the text of the message.",
      archetype: "private_message",
      target_recipients: "friend@example.com",
    }
    expect { post "/posts.json", params: message }.not_to change { User.count }
    expect(response.status).to eq(422)

    # The setting that this needs.
    SiteSetting.enable_staged_users = true
    expect { post "/posts.json", params: message }.to change { User.where(staged: true).count }.by(1)
  end

  it "does not let members change or add an address" do
    sign_in(member)
    put "/u/#{member.username}/preferences/email.json", params: { email: "me@example.com" }
    expect(response.status).to eq(403)
    post "/u/#{member.username}/preferences/email.json", params: { email: "me@example.com" }
    expect(response.status).to be_in([403, 410])
    expect(member.reload.emails).to eq(["#{member.username.downcase}@wallet.invalid"])
  end

  it "tells members in the forum and in the browser about a mention" do
    SiteSetting.push_notification_time_window_mins = 0
    member.push_subscriptions.create!(
      data: {
        endpoint: "https://fcm.googleapis.com/fcm/send/example",
        keys: {
          p256dh: "key",
          auth: "auth",
        },
      }.to_json,
      user_auth_token_id: UserAuthToken.generate!(user_id: member.id).id,
    )
    WebPush.expects(:payload_send).with(has_entry(endpoint: "https://fcm.googleapis.com/fcm/send/example")).at_least_once

    topic = Fabricate(:topic)
    PostCreator.create!(admin, topic_id: topic.id, raw: "Hello @#{member.username}, have a look at this.")
    expect(member.notifications.where(notification_type: Notification.types[:mentioned]).count).to eq(1)
  end

  it "runs the scheduled mail jobs" do
    expect { Jobs::EnqueueDigestEmails.new.execute({}) }.not_to raise_error
    expect { Jobs::PendingUsersReminder.new.execute({}) }.not_to raise_error
    expect { Jobs::PendingReviewablesReminder.new.execute({}) }.not_to raise_error
    expect { Jobs::PurgeUnactivated.new.execute({}) }.not_to raise_error
  end
end

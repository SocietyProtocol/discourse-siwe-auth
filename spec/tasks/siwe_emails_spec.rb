# frozen_string_literal: true

require "rails_helper"
require "rake"

RSpec.describe "siwe:emails:remove" do
  fab!(:member, :user)
  fab!(:no_wallet, :user)
  let(:address) { Eth::Key.new.address.to_s }
  let(:placeholder) { "#{address.downcase}@wallet.invalid" }
  let(:old_email) { "old.address@example.com" }
  let(:second_email) { "second@example.com" }

  before do
    Rake::Task.clear
    Rake::Task.define_task(:environment)
    load File.expand_path("../../lib/tasks/siwe_emails.rake", __dir__)
    SiteSetting.discourse_siwe_enabled = true
    SiteSetting.siwe_no_email = true

    member.update!(email: old_email)
    Fabricate(:secondary_email, user: member, email: second_email)
    link(member, address)
  end

  def link(user, uid)
    UserAssociatedAccount.create!(
      provider_name: "siwe",
      provider_uid: uid,
      user: user,
      last_used: Time.zone.now,
    )
  end

  def run(*args)
    task = Rake::Task["siwe:emails:remove"]
    task.reenable
    capture_stdout { task.invoke(*args) }
  end

  it "only reports by default, without any address" do
    output = run
    expect(output).to include("Would replace the address of: 1", member.username, no_wallet.username, "Dry run")
    expect(output).not_to include("@")
    expect(member.reload.email).to eq(old_email)
    expect(member.user_emails.count).to eq(2)
  end

  it "replaces the address and removes what is left of it" do
    member.email_tokens.create!(email: old_email, scope: EmailToken.scopes[:signup])
    EmailChangeRequest.create!(
      user: member,
      old_email: old_email,
      new_email: "next@example.com",
      change_state: EmailChangeRequest.states[:authorizing_new],
    )
    EmailLog.create!(email_type: "digest", to_address: old_email, user: member)
    SkippedEmailLog.create!(
      email_type: "digest",
      to_address: second_email,
      reason_type: SkippedEmailLog.reason_types[:exceeded_emails_limit],
    )
    Fabricate(:incoming_email, user: member, from_address: old_email)
    EmailLoginCode.generate!(email: old_email)
    invite = Fabricate(:invite, email: "friend@example.com")
    invite.update_columns(email: old_email)
    post = Fabricate(:post, user: member, raw_email: "From: #{old_email}")
    reviewable = Fabricate(:reviewable_user, target: member, payload: { email: old_email, username: member.username })
    history =
      UserHistory.create!(
        action: UserHistory.actions[:check_email],
        target_user_id: member.id,
        email: old_email,
        details: "was #{old_email} before",
        previous_value: old_email,
      )
    google =
      UserAssociatedAccount.create!(
        provider_name: "google_oauth2",
        provider_uid: "1",
        user: member,
        info: { email: old_email, name: "Member" },
        extra: { raw_info: { email: old_email } },
      )

    output = run("false")
    expect(output).to include(member.username, no_wallet.username)
    expect(output).not_to include("@")

    member.reload
    expect(member).to have_attributes(email: placeholder, active: true)
    expect(member.emails).to eq([placeholder])
    expect(member.email_confirmed?).to eq(true)
    expect(member.email_tokens).to be_empty
    expect(member.email_change_requests).to be_empty
    expect(EmailLog.count + SkippedEmailLog.count + IncomingEmail.count + EmailLoginCode.count).to eq(0)
    expect(invite.reload.email).to eq("removed@wallet.invalid")
    expect(post.reload.raw_email).to eq(nil)
    expect(reviewable.reload.payload).to eq("email" => "(removed)", "username" => member.username)
    expect(history.reload).to have_attributes(
      email: nil,
      details: "was (removed) before",
      previous_value: "(removed)",
    )
    expect(google.reload).to have_attributes(info: { "name" => "Member" }, extra: {})
    expect(no_wallet.reload.email).not_to end_with(".invalid")

    expect(run("false")).to include("Replaced the address of: 0")
  end

  it "leaves the rest of the accounts alone" do
    no_wallet_email = no_wallet.email
    post = Fabricate(:post, user: member)
    run("false")
    expect(post.reload.user).to eq(member)
    expect(member.reload.user_associated_accounts.first.provider_uid).to eq(address)
    expect(no_wallet.reload.email).to eq(no_wallet_email)
  end

  it "empties the mail logs of everybody and the list of blocked addresses" do
    EmailLog.create!(email_type: "digest", to_address: "Other@Example.com", cc_addresses: old_email)
    Fabricate(:incoming_email, to_addresses: "forum@example.com;#{old_email}", raw: "Cc: #{old_email}")
    no_wallet.email_tokens.create!(email: no_wallet.email, scope: EmailToken.scopes[:signup])
    ScreenedEmail.block("blocked@example.com")
    run("false")
    expect([EmailLog, IncomingEmail, EmailToken, ScreenedEmail].map(&:count)).to all(eq(0))
  end

  it "keeps a wallet blocked that staff blocked" do
    ScreenedEmail.block(placeholder)
    ScreenedEmail.block("blocked@example.com")
    run("false")
    expect(ScreenedEmail.pluck(:email)).to eq([placeholder])
  end

  it "clears the staff log, also after a merge and in any spelling" do
    admin = Fabricate(:admin)
    UserMerger.new(Fabricate(:user, email: "merged@example.com"), member, admin).merge!
    note =
      UserHistory.create!(
        action: UserHistory.actions[:custom_staff],
        acting_user_id: admin.id,
        subject: "Old.Address@Example.com",
        details: "wrote to Old.Address@Example.com and long.ago@example.com",
      )
    run("false")
    expect(UserHistory.where.not(email: nil)).to be_empty
    expect(note.reload).to have_attributes(
      subject: "(removed)",
      details: "wrote to (removed) and (removed)",
    )
  end

  it "takes addresses out of drafts and keeps the rest" do
    text = "Line one\n#{old_email} \u00e9 @#{no_wallet.username} logo@2x.png"
    data = { reply: text, recipients: "#{old_email},friend@example.com" }
    draft = Draft.create!(user: no_wallet, draft_key: "new_private_message", data: data.to_json)
    run("false")
    expect(JSON.parse(draft.reload.data)).to eq(
      "reply" => "Line one\n(removed) \u00e9 @#{no_wallet.username} logo@2x.png",
      "recipients" => "(removed),(removed)",
    )
  end

  it "keeps an invite to an address closed" do
    invite = Fabricate(:invite, email: "friend@example.com")
    invite.update_columns(custom_message: "Hi friend@example.com", description: "for friend@example.com")
    link = Fabricate(:invite, email: nil)
    run("false")
    expect(invite.reload).to have_attributes(
      email: "removed@wallet.invalid",
      custom_message: "Hi (removed)",
      description: "for (removed)",
    )
    expect(link.reload.email).to eq(nil)
  end

  it "clears linked logins and sign-on records of accounts that have a placeholder already" do
    run("false")
    login =
      UserAssociatedAccount.create!(
        provider_name: "google_oauth2",
        provider_uid: "1",
        user: member,
        info: { email: "third@example.com", nickname: "third@example.com" },
      )
    record =
      SingleSignOnRecord.create!(
        user: member,
        external_id: "7",
        external_email: "fourth@example.com",
        last_payload: "external_id=7&email=fourth%40example.com",
      )
    run("false")
    expect(login.reload.info).to eq("nickname" => "(removed)")
    expect(record.reload).to have_attributes(external_email: nil, last_payload: "external_id=7")
  end

  it "destroys user exports with their file and message" do
    topic = Fabricate(:post).topic
    upload = Fabricate(:upload)
    UserExport.create!(file_name: "user-list", user: no_wallet, topic: topic, upload: upload)
    run
    expect(UserExport.count).to eq(1)
    run("false")
    expect(UserExport.count).to eq(0)
    expect(Topic.with_deleted.exists?(topic.id)).to eq(false)
    expect(Upload.exists?(upload.id)).to eq(false)
  end

  it "lists staged accounts as not done" do
    staged = Fabricate(:staged)
    [run, run("false")].each do |output|
      expect(output).to match(/Not done, staged[^:]*: 1\n  #{staged.username}/)
    end
    expect(staged.reload.email).not_to end_with(".invalid")
  end

  describe "background jobs" do
    let(:retries) { Sidekiq::RetrySet.new }
    let(:dead) { Sidekiq::DeadSet.new }

    def job(klass, args)
      Sidekiq.dump_json("class" => klass, "jid" => SecureRandom.hex(12), "args" => [args], "queue" => "default")
    end

    before do
      retries.schedule(1.hour.from_now, Sidekiq.load_json(job("Jobs::UserEmail", to_address: old_email)))
      retries.schedule(1.hour.from_now, Sidekiq.load_json(job("Jobs::EmitWebHookEvent", payload: old_email)))
      retries.schedule(1.hour.from_now, Sidekiq.load_json(job("Jobs::UserEmail", user_id: 1)))
      retries.schedule(
        1.hour.from_now,
        Sidekiq.load_json(job("Jobs::UserEmail", to_address: old_email, current_site_id: "another")),
      )
      dead.kill(job("Jobs::ProcessPost", text: old_email), notify_failure: false)
    end

    after do
      retries.clear
      dead.clear
    end

    it "removes those that only mail or failed for good, and names the others" do
      expect(run).to match(/Would remove background jobs: 2\n/)
      expect([retries.size, dead.size]).to eq([4, 1])
      output = run("false")
      expect(output).to match(/still have work to do[^:]*: 1\n  Jobs::EmitWebHookEvent: 1/)
      expect(output).not_to include("@")
      expect([retries.size, dead.size]).to eq([3, 0])
    end
  end

  # Discourse stops a pattern after two seconds.
  it "does not stop at a background job that takes too long to search" do
    retries = Sidekiq::RetrySet.new
    slow = { "class" => "Jobs::EmitWebHookEvent", "jid" => "slow", "args" => [{ payload: "." * 40_000 }], "queue" => "default" }
    retries.schedule(1.hour.from_now, slow)
    output = run("false")
    expect(member.reload.email).to eq(placeholder)
    expect(output).to match(/still have work to do[^:]*: 1\n  Jobs::EmitWebHookEvent: 1/)
    expect(output).to include("Not covered here")
  ensure
    retries.clear
  end

  it "names settings with an address, without the address" do
    SiteSetting.contact_email = "contact@example.com"
    output = run("false")
    expect(output).to match(/Settings with an address[^:]*: 1\n  contact_email$/)
    expect(output).not_to include("@")
    expect(SiteSetting.contact_email).to eq("contact@example.com")
  end

  it "ends with a search of the whole database" do
    escaped = "<p>#{old_email}</p>".to_json
    Fabricate(:post, user: member, raw: "Write to Old.Address@example.com or somebody@example.net please")
    Fabricate(:post, user: member, raw: "Only somebody@example.net can help you with this")
    PluginStore.set("siwe-spec", "json", { text: "line\n#{old_email}" })
    UserCustomField.create!(user: member, name: "url", value: "https://example.com/?q=%3A#{old_email.sub("@", "%40")}")
    UserCustomField.create!(user: member, name: "html", value: escaped)
    UserCustomField.create!(user: member, name: "fine", value: "x@wallet.invalid logo@2x.png @name")
    DB.exec("CREATE SCHEMA backup; CREATE TABLE backup.users AS SELECT '#{old_email}'::varchar AS email")

    output = run("false")
    expect(output).to include(
      "public.posts.raw: 1 / 1",
      "public.plugin_store_rows.value: 1 / 0",
      "public.user_custom_fields.value: 2 / 0",
      "backup.users.email: 1 / 0",
    )
    expect(output).not_to match(/public\.(email_|invites|user_histories|drafts)/)
    expect(output).not_to include("@")
  end

  it "does not print the message of a database error" do
    error = ActiveRecord::StatementInvalid.new("Key (email)=(#{old_email}) already exists")
    DiscourseSiwe::NoEmail.stubs(:remove_everywhere_else).raises(error)
    expect { run("false") }.to raise_error(SystemExit).and output(/\AStopped by ActiveRecord::StatementInvalid[^@]*\z/).to_stderr
  end

  it "goes on after an account that cannot be changed" do
    later = Fabricate(:user)
    link(later, Eth::Key.new.address.to_s)
    DiscourseSiwe::NoEmail.stubs(:remove_from).with(member, anything).raises(ActiveRecord::RecordInvalid)
    DiscourseSiwe::NoEmail.stubs(:remove_from).with(later, anything).returns(true)
    output = run("false")
    expect(output).to match(/Failed.*#{member.username}/m)
    expect(member.reload.email).to eq(old_email)
  end

  it "works with a list of allowed email domains" do
    SiteSetting.allowed_email_domains = "example.com"
    run("false")
    expect(member.reload.email).to eq(placeholder)
  end

  it "names accounts that are not active" do
    member.update!(active: false)
    expect(run).to match(/not active.*#{member.username}/im)
  end

  it "refuses while the setting is off" do
    SiteSetting.siwe_no_email = false
    expect { run("false") }.to raise_error(SystemExit).and output(/siwe_no_email/).to_stderr
    expect(member.reload.email).to eq(old_email)
  end
end

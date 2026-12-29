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
    expect(invite.reload.email).to eq(placeholder)
    expect(post.reload.raw_email).to eq(nil)
    expect(reviewable.reload.payload).to eq("email" => placeholder, "username" => member.username)
    expect(history.reload).to have_attributes(
      email: nil,
      details: "was (removed) before",
      previous_value: "(removed)",
    )
    expect(google.reload).to have_attributes(info: { "name" => "Member" }, extra: {})
    expect(no_wallet.reload.email).not_to end_with(".invalid")

    expect(run("false")).to include("Replaced the address of: 0")
  end

  it "leaves the rest of the account and other people's records alone" do
    other_log = EmailLog.create!(email_type: "digest", to_address: no_wallet.email, user: no_wallet)
    post = Fabricate(:post, user: member)
    run("false")
    expect(post.reload.user).to eq(member)
    expect(member.reload.user_associated_accounts.first.provider_uid).to eq(address)
    expect(EmailLog.exists?(other_log.id)).to eq(true)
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

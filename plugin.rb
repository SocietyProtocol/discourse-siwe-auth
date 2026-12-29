# frozen_string_literal: true

# name: Web3 Outpost sign-in for Discourse
# about: Sign in with Ethereum and display your web3 identity (wallet, ENS, or Society Protocol outpost) in Discourse. Forked and extended from signinwithethereum/discourse-siwe-auth by Society Protocol.
# version: 1.12.0
# authors: Society Protocol
# url: https://github.com/SocietyProtocol/discourse-siwe-auth

enabled_site_setting :discourse_siwe_enabled
register_svg_icon 'fab-ethereum'
register_asset 'stylesheets/discourse-siwe-auth.scss'

%w[
  ../lib/omniauth/strategies/siwe.rb
].each { |path| load File.expand_path(path, __FILE__) }

# Discourse's plugin `gem` DSL signature is `gem(name, version, opts = {})` and
# it shells out to `gem install ... --ignore-dependencies`, so:
#   1) every gem MUST have an explicit version string as the 2nd positional arg
#      (passing `require: false` without a version makes Ruby treat the kwargs
#      hash as the version, breaking install with "Illformed requirement"),
#   2) every transitive dependency must be declared explicitly here in
#      install order (deps before dependents), since --ignore-dependencies
#      means Discourse will not auto-resolve them.
# `rubyzip` (a build-time dep of rbsecp256k1's extconf.rb) is installed
# system-wide via the `before_code` hook in app.yml; see README.

gem 'pkg-config',    '1.6.5',  require: false
gem 'mini_portile2', '2.8.9',  require: false
gem 'ffi',           '1.17.4', require: false
gem 'ffi-compiler',  '1.3.2',  require: false
gem 'konstructor',   '1.0.2',  require: false
gem 'scrypt',        '3.1.0',  require: false
gem 'keccak',        '1.3.3',  require: false

# Two gems ask for a version of a gem that Discourse already loads in a newer
# version, so activating them raises Gem::ConflictError:
#   - rbsecp256k1 wants rubyzip ~> 2.3, Discourse has 3.x. It only unpacks the
#     libsecp256k1 sources with it while it is being built, never at runtime.
#   - eth wants openssl ~> 3.3, newer Discourse versions have 4.x. It uses openssl
#     for encrypted key files and websockets. This plugin uses neither: it checks
#     signatures (rbsecp256k1) and hashes (keccak).
#
# Workaround: install the gem here and take that one line out of its installed
# gemspec. The `gem` call below then finds it installed and activates it.
# Safe to run again on every boot.
def self.install_without_dependency(name, version, dependency)
  gems_dir = File.expand_path("../gems/#{RUBY_VERSION}", __FILE__)
  spec_file = "#{gems_dir}/specifications/#{name}-#{version}.gemspec"

  unless File.exist?(spec_file)
    install_cmd = "gem install #{name} -v #{version} -i #{gems_dir} " \
                  "--no-document --ignore-dependencies --no-user-install"
    Bundler.with_unbundled_env { system(install_cmd) } ||
      raise("#{name} #{version} pre-install failed")
  end

  # Only the exact dependency line, so nothing else goes if the format changes.
  line = /^\s*s\.add_(?:runtime_)?dependency\(?\s*%q<#{Regexp.escape(dependency)}>.*?\)?\s*\n/
  spec = File.read(spec_file)
  return unless spec.match?(line)

  # Write and rename, so a concurrent reader never sees half a gemspec.
  tmp = "#{spec_file}.patching.#{Process.pid}"
  File.write(tmp, spec.sub(line, ''))
  File.rename(tmp, spec_file)
  Gem::Specification.reset
end

install_without_dependency('rbsecp256k1', '6.0.0', 'rubyzip')
gem 'rbsecp256k1', '6.0.0', require: false

# eth >= 0.5.16 is the first version that explicitly depends on `base64`,
# which Ruby 3.4 demoted from default-gem to bundled-gem. Its full transitive
# closure (bls12-381, httpx, etc.) must be declared since --ignore-dependencies
# prevents auto-install.
gem 'base64',        '0.3.0',  require: false
gem 'ecdsa',         '1.2.0',  require: false
gem 'h2c',           '0.2.1',  require: false
gem 'bls12-381',     '0.3.1',  require: false
gem 'http-2',        '1.1.3',  require: false
gem 'httpx',         '1.7.6',  require: false
install_without_dependency('eth', '0.5.17', 'openssl')
gem 'eth',           '0.5.17', require: false
gem 'siwe',          '1.1.2',  require: false

class ::SiweAuthenticator < ::Auth::ManagedAuthenticator
  def name
    'siwe'
  end

  def register_middleware(omniauth)
    omniauth.provider :siwe,
                      setup: lambda { |env|
                        strategy = env['omniauth.strategy']
                      }
  end

  def enabled?
    SiteSetting.discourse_siwe_enabled
  end

  def primary_email_verified?(_auth_token)
    false
  end

  def description_for_auth_hash(auth_token)
    auth_token&.provider_uid || super
  end

  # Disconnecting the wallet ends the access it gave.
  def revoke(user, skip_remote: false)
    wallet = UserAssociatedAccount.find_by(provider_name: name, user_id: user.id)&.provider_uid
    super.tap { end_access(user, wallet) }
  end

  # Discourse counts any password, passkey or other linked login. Here only those
  # count that the login page takes: without local logins it takes no password and
  # no passkey. A password does not count without a real address either: a changed
  # wallet leaves one that nobody knows, and only a mail could replace it.
  def only_way_in?(user)
    return false if description_for_user(user).blank?
    others = Discourse.enabled_authenticators.reject { |a| a.name == name }
    return false if others.any? { |a| a.description_for_user(user).present? }
    return true unless SiteSetting.enable_local_logins

    password = user.has_password? && !user.email.end_with?('.invalid')
    !password && !(SiteSetting.enable_passkeys && user.passkey_credential_ids.present?)
  end

  def after_authenticate(auth_token, existing_account: nil)
    previous_owner = UserAssociatedAccount.find_by(provider_name: name, provider_uid: auth_token&.uid)&.user
    result = super

    wallet = auth_token&.uid&.downcase
    return result unless wallet.present?

    # The wallet moved to another account: access moves with it.
    if previous_owner && previous_owner != result.user
      end_access(previous_owner, wallet)
    end

    info = auth_token[:info] || {}
    ens_name   = info[:nickname].presence
    ens_name   = nil if ens_name&.downcase == wallet
    ens_avatar = info[:image].presence

    if result.user
      look_up = false
      cf = result.user.custom_fields
      old_wallet = cf['wallet_address'].presence
      DiscourseSiwe::GroupSyncRunner.drop_access(result.user) if old_wallet && old_wallet != wallet
      DiscourseSiwe::DisplayNameApplier.update_identities(result.user) do
        if old_wallet != wallet
          DiscourseSiwe::IdentityStore.switch_wallet(result.user, wallet)
        elsif cf['ens_name'].present? && !DiscourseSiwe::EnsResolver.normalised?(cf['ens_name'])
          %w[ens_name ens_avatar preferred_identity].each { |field| cf[field] = nil }
        end
        cf['wallet_unlinked_at'] = nil
        cf['ens_name']   = ens_name   if ens_name
        cf['ens_avatar'] = ens_avatar if ens_avatar
        look_up = SiteSetting.siwe_society_enabled && DiscourseSiwe::IdentityStore.society_stale?(result.user)
        # Without the Society name there is nothing to prefer yet.
        cf['preferred_identity'] ||= DiscourseSiwe::IdentityStore.default_preference(cf) unless look_up
      end

      if look_up
        Jobs.enqueue(:refresh_siwe_identity, user_id: result.user.id)
      end
      enqueue_group_sync(result.user)
      enqueue_badge_sync(result.user)
    else
      result.extra_data = (result.extra_data || {}).merge(
        wallet_address: wallet,
        ens_name: ens_name,
        ens_avatar: ens_avatar,
      )
      result.name       = ens_name   if ens_name
      result.avatar_url = ens_avatar if ens_avatar
      skip_email(result, wallet) if SiteSetting.siwe_no_email
    end

    result
  end

  def after_create_account(user, auth_result)
    refuse_linked_wallet(user, auth_result)
    super
    extra = auth_result[:extra_data] || {}
    wallet = extra['wallet_address'] || extra[:wallet_address]

    # Group sync does not depend on Society identity resolution, so it is
    # enqueued before the siwe_society_enabled early return. The wallet is
    # stored first because the job reads it.
    if wallet.present?
      user.custom_fields['wallet_address'] = wallet.downcase
      user.save_custom_fields
      enqueue_group_sync(user)
      enqueue_badge_sync(user)
    end

    return unless SiteSetting.siwe_society_enabled
    return unless wallet.present?

    user.custom_fields['wallet_address'] = wallet.downcase
    user.custom_fields['ens_name']       = extra['ens_name']   || extra[:ens_name]
    user.custom_fields['ens_avatar']     = extra['ens_avatar'] || extra[:ens_avatar]

    society = DiscourseSiwe::IdentityResolver.resolve(wallet)
    DiscourseSiwe::IdentityStore.store_society(user, society)
    user.custom_fields['preferred_identity'] =
      DiscourseSiwe::IdentityStore.default_preference(user.custom_fields)
    user.save_custom_fields

    DiscourseSiwe::DisplayNameApplier.apply(user)
    user.save!
  end

  private

  # An admin may have given the wallet to an account while the sign-up form was
  # open. Discourse would move it; this error makes it answer "already taken".
  def refuse_linked_wallet(user, auth_result)
    uid = (auth_result[:extra_data] || {}).with_indifferent_access[:uid]
    owner = UserAssociatedAccount.lock.find_by(provider_name: name, provider_uid: uid)&.user
    raise ActiveRecord::RecordNotUnique, 'wallet already linked' if owner && owner != user
  end

  # Discourse keeps this in the session, activates a new account whose address
  # counts as checked, and refuses any other address the browser sends.
  def skip_email(result, wallet)
    result.email = DiscourseSiwe::NoEmail.placeholder(wallet)
    result.email_valid = true
  end

  # Groups go now; mirrored badges go in the next full mirror runs, which know
  # by the stored address that this account once had a wallet.
  def end_access(user, wallet)
    DiscourseSiwe::GroupSyncRunner.drop_access(user)
    DiscourseSiwe::IdentityStore.mark_unlinked(user, wallet&.downcase)
  end

  # Grants group access shortly after a login; removals are left to the
  # scheduled reconcile. Never allowed to break a login.
  def enqueue_group_sync(user)
    return unless %w[log enforce].include?(SiteSetting.siwe_group_sync_mode)

    Jobs.enqueue(:sync_siwe_user_groups, user_id: user.id)
  rescue StandardError => e
    Rails.logger.warn("[discourse-siwe-auth] could not enqueue group sync: #{e.class}")
  end

  # Mirrors the member's on-chain badges shortly after a login. The job
  # debounces itself; the network is never touched here.
  def enqueue_badge_sync(user)
    return unless SiteSetting.siwe_badges_sync_mode == 'enforce'

    Jobs.enqueue(:sync_siwe_user_badges, user_id: user.id)
  rescue StandardError => e
    Rails.logger.warn("[discourse-siwe-auth] could not enqueue badge sync: #{e.class}")
  end
end

auth_provider authenticator: ::SiweAuthenticator.new,
              icon: 'fab-ethereum',
              title_setting: :siwe_statement,
              full_screen_login: true

# Backfilled badge grants must not notify anyone. BadgeGranter.grant has no
# per-call switch, so the mirror turns this modifier on around one grant.
register_modifier(:badge_granter_suppress_notification) do |suppress, badge, _granted_at, _skip_new_user_tips|
  suppress || (defined?(DiscourseSiwe::BadgeMirrorRunner) && DiscourseSiwe::BadgeMirrorRunner.suppressing?(badge))
end

after_initialize do
  load File.expand_path('../lib/discourse_siwe/eth_rpc.rb', __FILE__)
  load File.expand_path('../lib/discourse_siwe/issued_message.rb', __FILE__)
  load File.expand_path('../lib/discourse_siwe/ens_resolver.rb', __FILE__)
  load File.expand_path('../lib/discourse_siwe/identity_resolver.rb', __FILE__)
  load File.expand_path('../lib/discourse_siwe/identity_store.rb', __FILE__)
  load File.expand_path('../lib/discourse_siwe/display_name_applier.rb', __FILE__)
  load File.expand_path('../lib/discourse_siwe/member_addresses.rb', __FILE__)
  load File.expand_path('../lib/discourse_siwe/no_email.rb', __FILE__)
  load File.expand_path('../lib/discourse_siwe/keep_only_wallet.rb', __FILE__)
  load File.expand_path('../lib/discourse_siwe/badge_group_mapping.rb', __FILE__)
  load File.expand_path('../lib/discourse_siwe/badge_ownership.rb', __FILE__)
  load File.expand_path('../lib/discourse_siwe/group_sync_planner.rb', __FILE__)
  load File.expand_path('../lib/discourse_siwe/badge_group_sync.rb', __FILE__)
  load File.expand_path('../lib/discourse_siwe/group_sync_runner.rb', __FILE__)
  load File.expand_path('../lib/discourse_siwe/gating_config.rb', __FILE__)
  load File.expand_path('../lib/discourse_siwe/gating_planner.rb', __FILE__)
  load File.expand_path('../lib/discourse_siwe/gating_audit.rb', __FILE__)
  load File.expand_path('../lib/discourse_siwe/gating_runner.rb', __FILE__)
  load File.expand_path('../lib/discourse_siwe/subgraph_client.rb', __FILE__)
  load File.expand_path('../lib/discourse_siwe/badge_content.rb', __FILE__)
  load File.expand_path('../lib/discourse_siwe/badge_catalog.rb', __FILE__)
  load File.expand_path('../lib/discourse_siwe/badge_mirror.rb', __FILE__)
  load File.expand_path('../lib/discourse_siwe/badge_mirror_runner.rb', __FILE__)
  load File.expand_path('../lib/discourse_siwe/system_badges.rb', __FILE__)
  load File.expand_path('../lib/discourse_siwe/wallet_change.rb', __FILE__)
  load File.expand_path('../app/controllers/discourse_siwe/auth_controller.rb', __FILE__)
  load File.expand_path('../app/controllers/discourse_siwe/admin_wallet_controller.rb', __FILE__)
  load File.expand_path('../app/jobs/regular/refresh_siwe_identity.rb', __FILE__)
  load File.expand_path('../app/jobs/regular/sync_siwe_user_groups.rb', __FILE__)
  load File.expand_path('../app/jobs/scheduled/siwe_group_sync.rb', __FILE__)
  load File.expand_path('../app/jobs/regular/sync_siwe_user_badges.rb', __FILE__)
  load File.expand_path('../app/jobs/scheduled/siwe_badge_mirror.rb', __FILE__)

  DiscourseSiwe::IdentityStore::FIELDS.each do |field|
    User.register_custom_field_type(field, :string)
  end

  reloadable_patch do
    UserEmail.attr_accessor :from_wallet
    EmailValidator.prepend DiscourseSiwe::NoEmail::RefuseEntered
    UserAuthenticator.prepend DiscourseSiwe::NoEmail::AcceptFromWallet
    UsersController.prepend DiscourseSiwe::KeepOnlyWallet
  end

  # Expose web3 identities only to the owning user.
  add_to_serializer(:user, :web3_identities) do
    DiscourseSiwe::IdentityStore.web3_identities(object)
  end

  add_to_serializer(:user, :include_web3_identities?) do
    scope&.user == object && DiscourseSiwe::MemberAddresses.linked?(object)
  end

  add_to_serializer(:admin_detailed_user, :siwe_wallet, include_condition: -> { scope.is_admin? }) do
    DiscourseSiwe::WalletChange.linked_wallet(object)
  end

  # Connecting a login takes the account lock and checks the session again, as
  # Discourse does for app keys. Else a request already running when an admin
  # changes the wallet could put another wallet in its place.
  reloadable_patch do
    Users::AssociateAccountsController.around_action :with_authenticated_session, only: :connect
  end

  Discourse::Application.routes.prepend do
    get  '/discourse-siwe/auth'           => 'discourse_siwe/auth#index'
    get  '/discourse-siwe/message'        => 'discourse_siwe/auth#message'
    post '/discourse-siwe/update-identity' => 'discourse_siwe/auth#update_identity'
    put  '/discourse-siwe/admin/users/:user_id/wallet' => 'discourse_siwe/admin_wallet#update',
         constraints: AdminConstraint.new
  end
end

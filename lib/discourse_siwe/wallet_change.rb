# frozen_string_literal: true

module DiscourseSiwe
  # Gives an account another wallet, for a member who lost theirs. Whoever has
  # the old wallet must not get in any more, so everything that opens the
  # account goes with it.
  module WalletChange
    Refused = Class.new(StandardError)

    module_function

    # Returns the new address in the form a sign-in stores. actor: for the staff log.
    # remove_email: whoever reads the mail of an account can set a new password.
    def call(user, address, actor:, remove_email: false)
      wallet = checked_address(address)
      user.with_credential_lock do
        user.reload
        refuse(:no_member) if !user.human? || user.staged? || user.anonymous_shadow?

        old_wallet = linked_wallet(user)
        refuse(:same) if old_wallet&.downcase == wallet.downcase
        # Discourse makes this address an admin: the old wallet could sign up again and be one.
        refuse(:developer) if old_wallet && Developer.configured_email?(NoEmail.address(old_wallet))
        free(wallet)

        GroupSyncRunner.drop_access(user)
        drop_pictures(user)
        user.user_associated_accounts.destroy_all
        UserAssociatedAccount.create!(provider_name: 'siwe', provider_uid: wallet, user: user, last_used: Time.zone.now)
        DisplayNameApplier.update_identities(user) { IdentityStore.switch_wallet(user, wallet.downcase) }
        NoEmail.move_to(user, wallet, remove_real: remove_email)
        end_access(user)

        StaffActionLogger.new(actor)
                         .log_custom('siwe_change_wallet', previous_value: old_wallet, new_value: wallet)
                         .update!(target_user: user)
      end
      user.logged_out # Tells open pages. Their sessions are gone already.
      wallet
    rescue ActiveRecord::RecordNotUnique
      refuse(:busy)
    end

    def linked_wallet(user)
      UserAssociatedAccount.find_by(provider_name: 'siwe', user_id: user.id)&.provider_uid
    end

    def checked_address(address)
      address = address.to_s.strip
      refuse(:invalid) unless address.match?(/\A0x\h{40}\z/)
      refuse(:zero) if address.match?(/\A0x0{40}\z/)
      Eth::Address.new(address).checksummed
    rescue Eth::Address::CheckSumError
      refuse(:checksum)
    end

    # A sign-up that was begun but not finished leaves a row without an account.
    def free(wallet)
      rows = UserAssociatedAccount.where(provider_name: 'siwe').where('lower(provider_uid) = ?', wallet.downcase).lock.to_a
      owner = rows.filter_map(&:user).first
      refuse(:taken, username: owner.username) if owner
      rows.each(&:destroy!)
    end

    # The next sign-in brings the picture of the new wallet.
    def drop_pictures(user)
      urls = user.custom_fields.values_at('ens_avatar', 'society_avatar').compact_blank
      ids = Upload.where(origin: urls).pluck(:id) + user.user_associated_accounts.pluck(:avatar_upload_id).compact
      user.update!(uploaded_avatar_id: nil) if ids.include?(user.uploaded_avatar_id)
      user.user_avatar&.update!(custom_upload_id: nil) if ids.include?(user.user_avatar&.custom_upload_id)
    end

    # A new password that nobody knows makes Discourse end all sessions, app
    # keys, mailed links and one-time logins. The second factor stays: alone it
    # opens nothing, and it protects a member whom somebody else pretends to be.
    def end_access(user)
      user.all_security_keys.where(factor_type: UserSecurityKey.factor_types[:first_factor]).destroy_all
      ApiKey.active.where(user_id: user.id).update_all(revoked_at: Time.zone.now)
      user.revoke_connected_apps_on_password_change = true
      user.password = SecureRandom.hex
      user.save!
    end

    def refuse(reason, **values)
      raise Refused, I18n.t("discourse_siwe.change_wallet.#{reason}", **values)
    end
  end
end

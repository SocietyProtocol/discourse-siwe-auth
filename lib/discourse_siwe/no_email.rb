# frozen_string_literal: true

module DiscourseSiwe
  # Accounts without an email address (siwe_no_email). Discourse needs one row
  # per account, and never mails or matches an address under the reserved
  # domain .invalid.
  module NoEmail
    DOMAIN = 'wallet.invalid'
    REMOVED = '(removed)'

    # A person who could enter such an address would hold the one of somebody
    # else's wallet, so only a sign-in with the wallet may store it.
    module RefuseEntered
      def validate_each(record, attribute, value)
        super
        return unless value.to_s.strip.downcase.end_with?("@#{DOMAIN}")
        return if record.is_a?(UserEmail) && record.from_wallet

        record.errors.add(attribute, I18n.t('user.email.not_allowed'))
      end
    end

    # A sign-up in Discourse, where the session names the wallet that signed.
    module AcceptFromWallet
      def start
        super
        @user.primary_email.from_wallet = true if authenticated? && @auth_result.authenticator_name == 'siwe'
      end
    end

    module_function

    # Somebody may have entered the address as their own before this plugin refused
    # it. That account is somebody else's: the wallet gets another address.
    def placeholder(wallet)
      wallet = wallet.downcase
      address = "#{wallet}@#{DOMAIN}"
      taken = UserEmail.where('lower(email) = :a OR lower(normalized_email) = :a', a: address).exists?
      taken ? "#{wallet}-#{SecureRandom.hex(8)}@#{DOMAIN}" : address
    end

    def accounts_with_email
      real = UserEmail.where("email NOT LIKE '%.invalid'").select(:user_id)
      User.human_users.where(staged: false, id: real).order(:id)
    end

    # Cannot be undone. Follows Discourse's own UserAnonymizer.
    def remove_from(user, wallet)
      User.transaction do
        old = user.user_emails.pluck(:email)
        old += user.user_associated_accounts.pluck(Arel.sql("info->>'email'")).compact.map(&:downcase)
        old += user.email_change_requests.pluck(:old_email, :new_email).flatten.compact
        old = old.uniq.reject { |email| email.end_with?('.invalid') }
        new = user.email.end_with?('.invalid') ? user.email : placeholder(wallet)

        # The list of allowed domains is meant for sign-ups.
        user.primary_email.skip_validate_email = true
        user.primary_email.update!(email: new)
        user.user_emails.secondary.where("email NOT LIKE '%.invalid'").destroy_all
        user.email_change_requests.destroy_all
        user.email_tokens.destroy_all
        user.oauth2_user_infos.destroy_all
        user.single_sign_on_record&.destroy!
        user.user_associated_accounts.where.not(provider_name: 'siwe').find_each do |account|
          account.update!(info: account.info.except('email'), extra: {}, credentials: {})
        end

        EmailLog.where(user_id: user.id).or(EmailLog.where(to_address: old)).delete_all
        SkippedEmailLog.where(user_id: user.id).or(SkippedEmailLog.where(to_address: old)).delete_all
        IncomingEmail.where(user_id: user.id).or(IncomingEmail.where(from_address: old)).delete_all
        EmailLoginCode.where(email: old).delete_all
        Invite.with_deleted.where(email: old).update_all(email: new)
        Post.with_deleted.where(user_id: user.id).where.not(raw_email: nil).update_all(raw_email: nil)
        ReviewableUser.where(target_id: user.id).find_each do |reviewable|
          reviewable.update!(payload: reviewable.payload.merge('email' => new)) if reviewable.payload&.key?('email')
        end
        remove_from_staff_log(user, old)
      end
    end

    def remove_from_staff_log(user, old)
      entries = UserHistory.where(target_user_id: user.id).or(UserHistory.where(acting_user_id: user.id))
      entries.where(email: old).update_all(email: nil)
      UserHistory.where(email: old).update_all(email: nil)
      %w[details context previous_value new_value].product(old).each do |column, email|
        entries.where("strpos(#{column}, ?) > 0", email)
               .update_all(["#{column} = replace(#{column}, ?, ?)", email, REMOVED])
      end
    end
  end
end

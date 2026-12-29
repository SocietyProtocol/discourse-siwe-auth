# frozen_string_literal: true

module DiscourseSiwe
  # Applies the user's preferred web3 identity to their Discourse profile.
  # - user.name (display name)
  # - user avatar download job, if the chosen identity has an avatar URL
  # Username is intentionally never changed by this feature.
  module DisplayNameApplier
    module_function

    def apply(user, picture: true)
      identities = IdentityStore.web3_identities(user)
      pref = identities[:preferred_identity]

      new_name = display_name_for(pref, identities)
      user.name = new_name if new_name.present?

      avatar_url = avatar_for(pref, identities)
      enqueue_avatar_download(user, avatar_url) if picture && avatar_url.present?
    end

    # Saves the identity changes made in the block. A display name that came
    # from an identity the block removed is replaced; any other name stays.
    def update_identities(user)
      was_identity = identity_names(user).include?(user.name)
      yield
      user.save_custom_fields
      return if !was_identity || identity_names(user).include?(user.name)

      apply(user)
      user.save
    end

    # Saves a new lookup made in the block and shows the preferred identity.
    # A name or picture that the member chose stays.
    def refresh(user)
      own_name = user.name if user.name.present? && !from_identity?(user)
      own_picture = user.uploaded_avatar_id && Upload.exists?(id: user.uploaded_avatar_id, origin: nil)
      yield
      user.save_custom_fields
      apply(user, picture: !own_picture)
      user.name = own_name if own_name
      user.save!
    end

    # A sign-up without an ENS name suggests the whole address as the name.
    def from_identity?(user)
      identity_names(user).include?(user.name) || user.name.casecmp?(user.custom_fields['wallet_address'].to_s)
    end

    def identity_names(user)
      %w[wallet ens society].map { |pref| display_name_for(pref, user.custom_fields.symbolize_keys) }.compact_blank
    end

    def display_name_for(pref, identities)
      case pref
      when 'society'
        identities[:society_name]
      when 'ens'
        identities[:ens_name]
      when 'wallet'
        wallet = identities[:wallet_address]
        wallet.present? ? "#{wallet[0..5]}…#{wallet[-4..-1]}" : nil
      end
    end

    def avatar_for(pref, identities)
      case pref
      when 'society' then identities[:society_avatar]
      when 'ens'     then identities[:ens_avatar]
      else nil
      end
    end

    def enqueue_avatar_download(user, url)
      Jobs.enqueue(:download_avatar_from_url, user_id: user.id, url: url)
    rescue StandardError => e
      if defined?(Rails) && Rails.respond_to?(:logger) && Rails.logger
        Rails.logger.warn("[discourse-siwe-auth] Failed to enqueue avatar download: #{e.message}")
      end
    end
  end
end

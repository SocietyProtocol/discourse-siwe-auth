# frozen_string_literal: true

module DiscourseSiwe
  # On-chain address a forum member may hold badges on: the wallet that is
  # linked to their account now (Discourse's associated account), in lowercase.
  # The wallet_address custom field is only a note of the last linked wallet.
  module MemberAddresses
    ADDRESS = /\A0x[0-9a-f]{40}\z/

    module_function

    def normalize(value)
      address = value.to_s.strip.downcase
      address.match?(ADDRESS) ? address : nil
    end

    # { user_id => address } for every linked wallet. A wallet counts for one
    # account only: the one that used it last.
    def linked
      UserAssociatedAccount.where(provider_name: 'siwe').where.not(user_id: nil).order(:last_used)
                           .pluck(:provider_uid, :user_id).to_h { |uid, user_id| [uid.downcase, user_id] }.invert
    end

    # { user_id => address } of the last linked wallet, also after it is gone.
    def stored
      UserCustomField.where(name: 'wallet_address').where.not(value: [nil, '']).pluck(:user_id, :value).to_h
    end

    def linked?(user)
      UserAssociatedAccount.exists?(provider_name: 'siwe', user_id: user.id)
    end

    # fields: the user's custom fields (string keys).
    # Returns a de-duplicated array of lowercase addresses (at most one).
    def addresses_for(fields)
      fields ||= {}
      wallet = normalize(fields['wallet_address'])
      wallet ? [wallet] : []
    end
  end
end

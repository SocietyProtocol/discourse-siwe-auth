# frozen_string_literal: true

module Jobs
  class RefreshSiweIdentity < ::Jobs::Base
    def execute(args)
      return unless SiteSetting.siwe_society_enabled

      user = User.find_by(id: args[:user_id])
      return unless user
      return unless DiscourseSiwe::IdentityStore.society_stale?(user)

      wallet = user.custom_fields['wallet_address']
      return unless wallet.present?

      society = DiscourseSiwe::IdentityResolver.resolve(wallet)
      user.with_credential_lock do
        user.reload
        # The account may have got another wallet during the lookup.
        next if user.custom_fields['wallet_address'] != wallet

        DiscourseSiwe::DisplayNameApplier.refresh(user) { DiscourseSiwe::IdentityStore.store_society(user, society) }
      end
    end
  end
end

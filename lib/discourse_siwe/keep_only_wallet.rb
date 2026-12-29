# frozen_string_literal: true

module DiscourseSiwe
  # Nobody can remove a wallet from an account that nothing else opens.
  # This is not in can_revoke? or revoke: Discourse uses both to replace a wallet
  # with another one, too.
  module KeepOnlyWallet
    def revoke_account
      if params[:provider_name] == 'siwe'
        user = fetch_user_from_params
        guardian.ensure_can_edit!(user)
        if SiweAuthenticator.new.only_way_in?(user)
          return render json: { success: false, message: I18n.t('siwe.only_way_in') }
        end
      end
      super
    end
  end
end

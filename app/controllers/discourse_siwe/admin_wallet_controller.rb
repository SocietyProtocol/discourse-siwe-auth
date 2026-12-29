# frozen_string_literal: true

module DiscourseSiwe
  class AdminWalletController < ::Admin::AdminController
    requires_plugin 'Web3 Outpost sign-in for Discourse'

    def update
      user = User.find_by(id: params[:user_id])
      raise Discourse::NotFound unless user

      if user.admin? && !confirmed_session?
        return render_json_error(I18n.t('discourse_siwe.change_wallet.unconfirmed_session'),
                                 type: 'siwe_unconfirmed_session', status: 403)
      end

      wallet = WalletChange.call(user, params[:wallet], actor: current_user,
                                                        remove_email: params[:remove_email].to_s == 'true')
      render json: { wallet: wallet }
    rescue WalletChange::Refused => e
      render_json_error(e.message, status: 422)
    end

    private

    # The same rule Discourse has for a password or a second factor of one's own.
    def confirmed_session?
      Auth::SessionConfirmation.fresh_login?(request, current_user) ||
        Auth::SessionConfirmation.confirmed?(request, current_user, local_logins_available: SiteSetting.enable_local_logins)
    end
  end
end

# frozen_string_literal: true

module DiscourseSiwe
  class AuthController < ::ApplicationController
    skip_before_action :check_xhr, only: %i[index]
    skip_before_action :redirect_to_login_if_required, only: %i[index message]

    def index
      raise ApplicationController::RenderEmpty
    end

    def message
      RateLimiter.new(nil, "siwe-message-#{request.remote_ip}", 30, 1.minute).performed!

      eth_account = params[:eth_account]
      chain_id = params[:chain_id]

      unless eth_account.present? && eth_account.match?(/\A0x[0-9a-fA-F]{40}\z/)
        return render json: { error: "Invalid Ethereum address" }, status: 400
      end

      # The zero address is not a wallet.
      if eth_account.match?(/\A0x0{40}\z/)
        return render json: { error: "Invalid Ethereum address" }, status: 400
      end

      unless chain_id.present? && chain_id.match?(/\A[1-9][0-9]*\z/)
        return render json: { error: "Invalid chain ID" }, status: 400
      end

      message = DiscourseSiwe::IssuedMessage.create(eth_account, chain_id)
      # Ties the message to this browser; the message itself stays on the server.
      session[:nonce] = message.nonce

      render json: { message: message.prepare_message }
    end

    IDENTITIES = %w[wallet ens society].freeze

    def update_identity
      raise Discourse::NotLoggedIn unless current_user

      preferred = params[:preferred_identity]
      unless IDENTITIES.include?(preferred)
        return render json: { error: 'Invalid identity type' }, status: 400
      end

      unless DiscourseSiwe::MemberAddresses.linked?(current_user)
        return render json: { error: 'No wallet connected' }, status: 400
      end

      identities = DiscourseSiwe::IdentityStore.web3_identities(current_user)
      case preferred
      when 'ens'
        return render json: { error: 'No ENS name available' }, status: 400 if identities[:ens_name].blank?
      when 'society'
        return render json: { error: 'No Society identity available' }, status: 400 if identities[:society_badge_id].blank?
      end

      current_user.custom_fields['preferred_identity'] = preferred
      current_user.save_custom_fields

      DiscourseSiwe::DisplayNameApplier.apply(current_user)
      current_user.save!

      render json: { success: true, preferred_identity: preferred }
    end
  end
end

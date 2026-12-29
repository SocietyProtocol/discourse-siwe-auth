# frozen_string_literal: true

require 'eth'
require 'siwe'

module DiscourseSiwe
  # The sign-in messages this server handed out. Each is kept on the server
  # until it is used, once, or until it expires.
  module IssuedMessage
    LIFETIME = 5.minutes

    module_function

    # address: 0x and 40 hex digits, any case.
    def create(address, chain_id)
      now = Time.now.utc
      message = Siwe::Message.new(
        Discourse.base_url.delete_prefix("#{Discourse.base_protocol}://"),
        Eth::Address.new(address.downcase).checksummed,
        Discourse.base_url,
        '1',
        {
          issued_at: now.iso8601,
          expiration_time: (now + LIFETIME).iso8601,
          statement: SiteSetting.siwe_statement,
          nonce: Siwe::Util.generate_nonce,
          chain_id: chain_id,
        },
      )
      Discourse.redis.setex(key(message.nonce), LIFETIME.to_i, message.to_json_string)
      message
    end

    # Reads and deletes in one step, so of two requests only one gets it.
    def take(nonce)
      stored = Discourse.redis.getdel(key(nonce)) if nonce.present?
      stored && Siwe::Message.from_json_string(stored)
    end

    def key(nonce)
      "siwe-message:#{nonce}"
    end
  end
end

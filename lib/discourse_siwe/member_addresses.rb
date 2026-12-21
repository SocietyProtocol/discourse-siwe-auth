# frozen_string_literal: true

module DiscourseSiwe
  # On-chain address a forum member may hold badges on: their signed-in
  # wallet_address custom field, normalized to lowercase.
  module MemberAddresses
    ADDRESS = /\A0x[0-9a-f]{40}\z/

    module_function

    def normalize(value)
      address = value.to_s.strip.downcase
      address.match?(ADDRESS) ? address : nil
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

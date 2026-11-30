# frozen_string_literal: true

require 'net/http'
require 'json'

module DiscourseSiwe
  # Resolves a Society Protocol profile badge for an Ethereum address.
  # Uses the configured subgraph by default and falls back to direct RPC calls.
  # Every failure path returns nil so login is never blocked.
  class IdentityResolver
    # Standard ERC-1155 selectors.
    BALANCE_OF_SELECTOR = '00fdd58e'
    URI_SELECTOR        = '0e89341c'

    # SocietyProtocolBadges.profileBadgeId(address)
    PROFILE_BADGE_ID_SELECTOR = EthRpc.bin_to_hex(
      EthRpc.keccak256('profileBadgeId(address)')[0, 4]
    ).freeze

    # The production query gateway only runs persisted documents, matched by
    # operation name and by the exact canonical text. This is the registered
    # `User` document (web3-app-subgraph infra/query-gateway/generated/
    # registry.js); change it only together with the registry.
    USER_OPERATION = 'User'
    USER_QUERY = <<~GRAPHQL
      query User($id: ID!) {
        user(id: $id) {
          id
          name
          bio
          imageUrl
          metadata {
            name
            bio
            imageUrl
          }
          communities(first: 1000) {
            id
          }
          profile {
            id
          }
          invitedBy {
            id
            name
            bio
            imageUrl
            metadata {
              name
              bio
              imageUrl
            }
          }
          badges(first: 1000, where: {isProfile: false}) {
            id
            name
            description
            isOfficial
            isCommunity
            uri
            hookAddress
            imageUrl
            metadata {
              description
              imageUrl
            }
            creatorAddress
            createdAt
            holdersCount
            community {
              id
              name
            }
            createdBy {
              id
              name
              bio
              imageUrl
              metadata {
                name
                bio
                imageUrl
              }
            }
          }
          managedBadges(first: 1000, where: {isProfile: false}) {
            id
            name
            description
            isOfficial
            isCommunity
            uri
            hookAddress
            imageUrl
            metadata {
              description
              imageUrl
            }
            creatorAddress
            createdAt
            holdersCount
            createdBy {
              id
              name
              bio
              imageUrl
              metadata {
                name
                bio
                imageUrl
              }
            }
          }
        }
      }
    GRAPHQL

    # The registered `Users` document (same registry). It selects exactly the
    # fields this resolver reads, so a batch of addresses costs one light
    # request instead of one heavy `User` request each. Its where filter takes
    # id_in on the gateway's staging policy (up to 64 values per array).
    USERS_OPERATION = 'Users'
    USERS_QUERY = <<~GRAPHQL
      query Users($first: Int!, $skip: Int!, $orderBy: User_orderBy!, $orderDirection: OrderDirection!, $where: User_filter) {
        users(
          first: $first
          skip: $skip
          orderBy: $orderBy
          orderDirection: $orderDirection
          where: $where
        ) {
          id
          name
          bio
          imageUrl
          metadata {
            name
            bio
            imageUrl
          }
          profile {
            id
          }
        }
      }
    GRAPHQL

    # The gateway's maxArrayLength for the Users policy.
    MAX_IDS_PER_REQUEST = 64

    # Returned instead of nil when a lookup could not be completed (network
    # error, gateway rejection, bad response). nil means "looked it up and
    # there is no profile"; this means "unknown, change nothing".
    LOOKUP_FAILED = :lookup_failed
    ADDRESS_RE = /\A0x[0-9a-fA-F]{40}\z/.freeze
    FILEBASE_GATEWAY = 'https://ipfs.filebase.io/ipfs/'

    def self.resolve(wallet_address)
      new(wallet_address).resolve
    end

    # The forum address is the member's Light Account, whose Society profile
    # may not exist yet. Fall back to the owner EOA's profile in that case.
    #
    # Returns a profile hash, nil when there is no profile, or LOOKUP_FAILED
    # when the answer is unknown (callers must then keep what they have).
    def self.resolve_with_owner(wallet_address, owner_address)
      resolve_many([[wallet_address, owner_address]]).first
    end

    # Resolves many [wallet, owner] pairs, returning one result per pair in
    # the same order (each as resolve_with_owner would answer it).
    #
    # With the subgraph configured, the wallet and owner addresses of up to
    # MAX_IDS_PER_REQUEST / 2 members go out as one `Users` request with
    # where: { id_in: [...] }, and the wallet row wins over the owner row.
    # When such a request fails (gateway down, or a gateway whose Users policy
    # does not allow id_in yet), those pairs take the per-address path, which
    # is the `User` document and then RPC, exactly as before batching.
    def self.resolve_many(pairs)
      pairs = pairs.map { |wallet, owner| [wallet.to_s.downcase, owner.to_s.strip.downcase] }
      return pairs.map { |wallet, owner| resolve_each(wallet, owner) } unless batch_lookup?

      results = Array.new(pairs.size)
      batches_of(pairs).each do |indexes, ids|
        rows = fetch_users(ids)
        indexes.each do |i|
          wallet, owner = pairs[i]
          results[i] =
            if rows == LOOKUP_FAILED
              resolve_each(wallet, owner)
            else
              pick(rows[wallet] && profile_from_row(rows[wallet]),
                   owner_lookup?(wallet, owner),
                   rows[owner] && profile_from_row(rows[owner]))
            end
        end
      end
      results
    end

    # The rule shared by both paths: the wallet's profile first, then the
    # owner's; no profile on either is nil unless either lookup failed.
    def self.pick(society, owner_lookup, from_owner)
      return society if profile?(society)
      return society unless owner_lookup
      return from_owner if profile?(from_owner)

      [society, from_owner].include?(LOOKUP_FAILED) ? LOOKUP_FAILED : nil
    end

    def self.owner_lookup?(wallet, owner)
      owner = owner.to_s.strip.downcase
      !owner.empty? && owner != wallet.to_s.downcase
    end

    # The per-address path: one `User` request (then RPC) per address.
    def self.resolve_each(wallet, owner)
      society = resolve(wallet)
      return society if profile?(society)
      return society unless owner_lookup?(wallet, owner)

      pick(society, true, resolve(owner))
    end

    def self.batch_lookup?
      SiteSetting.siwe_society_enabled &&
        SiteSetting.siwe_identity_resolution_mode == 'subgraph' &&
        !SiteSetting.siwe_society_subgraph_url.to_s.strip.empty?
    end

    # Groups pair indexes so that each group's distinct valid addresses fit
    # in one request. Returns [[indexes, ids], ...].
    def self.batches_of(pairs)
      batches = []
      indexes = []
      ids = []
      pairs.each_with_index do |(wallet, owner), i|
        wanted = [wallet]
        wanted << owner if owner_lookup?(wallet, owner)
        wanted = wanted.select { |a| a.match?(ADDRESS_RE) }
        extra = wanted - ids
        if ids.size + extra.size > MAX_IDS_PER_REQUEST
          batches << [indexes, ids]
          indexes = []
          ids = []
          extra = wanted
        end
        indexes << i
        ids.concat(extra)
      end
      batches << [indexes, ids] unless indexes.empty?
      batches
    end

    # { id => row } for the given lowercase addresses (a missing id means no
    # User entity), or LOOKUP_FAILED.
    def self.fetch_users(ids)
      return {} if ids.empty?

      data = new(nil).post_subgraph(USERS_OPERATION, USERS_QUERY, {
        first: ids.size, skip: 0, orderBy: 'name', orderDirection: 'asc', where: { id_in: ids },
      })
      return LOOKUP_FAILED if data == LOOKUP_FAILED

      users = data['users']
      return LOOKUP_FAILED unless users.is_a?(Array) && users.all? { |row| row.is_a?(Hash) }

      users.each_with_object({}) { |row, by_id| by_id[row['id'].to_s.downcase] = row }
    end

    def self.profile_from_row(row)
      new(nil).profile_from_row(row)
    end

    def self.profile?(society)
      return false unless society.is_a?(Hash)

      !society[:badge_id].to_s.strip.empty? || !society[:name].to_s.strip.empty?
    end

    def initialize(wallet_address)
      @wallet_address = wallet_address.to_s.downcase
    end

    # Returns { badge_id:, name:, bio:, avatar:, uri: }, nil when the address
    # has no Society profile, or LOOKUP_FAILED when it could not be determined.
    def resolve
      return nil unless SiteSetting.siwe_society_enabled
      return nil unless @wallet_address.match?(ADDRESS_RE)

      if SiteSetting.siwe_identity_resolution_mode == 'subgraph' &&
         !SiteSetting.siwe_society_subgraph_url.to_s.strip.empty?
        subgraph = via_subgraph
        return subgraph if subgraph.is_a?(Hash) || subgraph.nil?

        # Subgraph failed: try the chain, but keep "unknown" if that is empty.
        via_rpc || LOOKUP_FAILED
      else
        via_rpc
      end
    end

    # Sends one persisted operation; returns the "data" hash or LOOKUP_FAILED.
    # Public for the batch path (resolve_many).
    def post_subgraph(operation, query, variables)
      uri = URI(SiteSetting.siwe_society_subgraph_url)
      http = Net::HTTP.new(uri.host, uri.port)
      http.use_ssl = uri.scheme == 'https'
      http.open_timeout = 10
      http.read_timeout = 10

      headers = { 'Content-Type' => 'application/json' }
      token = subgraph_token
      headers['Authorization'] = "Bearer #{token}" unless token.empty?

      req = Net::HTTP::Post.new(uri.path.empty? ? '/' : uri.path, headers)
      req.body = { query: query, operationName: operation, variables: variables }.to_json

      response = http.request(req)
      unless response.code.to_i == 200
        log_warn("[discourse-siwe-auth] Society subgraph HTTP #{response.code} (#{operation})")
        return LOOKUP_FAILED
      end

      body = JSON.parse(response.body)
      unless body.is_a?(Hash)
        log_warn("[discourse-siwe-auth] Society subgraph returned a non-object body (#{operation})")
        return LOOKUP_FAILED
      end
      if body['errors'].is_a?(Array) && !body['errors'].empty?
        log_warn("[discourse-siwe-auth] Society subgraph error (#{operation}): #{body['errors'].first.inspect}")
        return LOOKUP_FAILED
      end
      return LOOKUP_FAILED unless body['data'].is_a?(Hash)

      body['data']
    rescue StandardError => e
      log_warn("[discourse-siwe-auth] Society subgraph error (#{operation}): #{e.message}")
      LOOKUP_FAILED
    end

    def profile_from_row(data)
      profile = data['profile'] || {}
      metadata = data['metadata'] || {}
      {
        badge_id: profile['id'],
        name:   first_non_empty(data['name'], metadata['name']),
        bio:    first_non_empty(data['bio'], metadata['bio']),
        avatar: normalize_url(
          first_non_empty(data['imageUrl'], metadata['imageUrl'])
        ),
        uri:    nil,
      }
    end

    private

    # Hash (profile), nil (no such user / no profile), or LOOKUP_FAILED.
    def via_subgraph
      data = post_subgraph(USER_OPERATION, USER_QUERY, { id: @wallet_address })
      return LOOKUP_FAILED if data == LOOKUP_FAILED

      row = data['user']
      return nil unless row

      profile_from_row(row)
    end

    def subgraph_token
      value = SiteSetting.respond_to?(:siwe_society_subgraph_token) ? SiteSetting.siwe_society_subgraph_token : ''
      value.to_s.strip
    end

    def via_rpc
      return nil unless DiscourseSiwe::EthRpc.rpc_url
      contract = SiteSetting.siwe_society_badges_contract.to_s
      return nil unless contract.match?(/\A0x[0-9a-fA-F]{40}\z/)

      http = DiscourseSiwe::EthRpc.connection
      http.start do
        badge_id_hex = DiscourseSiwe::EthRpc.eth_call(
          contract,
          "0x#{PROFILE_BADGE_ID_SELECTOR}#{DiscourseSiwe::EthRpc.encode_address(@wallet_address)}",
          http: http
        )
        badge_id = DiscourseSiwe::EthRpc.decode_uint256(badge_id_hex)
        return nil if badge_id.nil? || badge_id.zero?

        balance_hex = DiscourseSiwe::EthRpc.eth_call(
          contract,
          "0x#{BALANCE_OF_SELECTOR}" \
            "#{DiscourseSiwe::EthRpc.encode_address(@wallet_address)}" \
            "#{DiscourseSiwe::EthRpc.encode_uint256(badge_id)}",
          http: http
        )
        balance = DiscourseSiwe::EthRpc.decode_uint256(balance_hex)
        return nil if balance.nil? || balance.zero?

        uri_hex = DiscourseSiwe::EthRpc.eth_call(
          contract,
          "0x#{URI_SELECTOR}#{DiscourseSiwe::EthRpc.encode_uint256(badge_id)}",
          http: http
        )
        metadata_uri = DiscourseSiwe::EthRpc.decode_string(uri_hex)
        meta = fetch_metadata(metadata_uri)

        {
          badge_id: badge_id.to_s,
          name:   first_non_empty(meta&.dig('name')),
          bio:    first_non_empty(meta&.dig('bio'), meta&.dig('description')),
          avatar: normalize_url(
            first_non_empty(meta&.dig('imageUrl'), meta&.dig('image'))
          ),
          uri:    metadata_uri,
        }
      end
    rescue StandardError => e
      log_warn("[discourse-siwe-auth] Society RPC resolution error: #{e.message}")
      LOOKUP_FAILED
    end

    def fetch_metadata(metadata_uri)
      url = normalize_url(metadata_uri)
      return nil if url.to_s.strip.empty?

      uri = URI(url)
      http = Net::HTTP.new(uri.host, uri.port)
      http.use_ssl = uri.scheme == 'https'
      http.open_timeout = 10
      http.read_timeout = 10
      JSON.parse(http.request(Net::HTTP::Get.new(uri.request_uri)).body)
    rescue StandardError
      nil
    end

    def normalize_url(url)
      value = url.to_s.strip
      return nil if value.empty?
      return nil if value.start_with?('data:')

      if value.start_with?('ipfs://')
        value = "#{FILEBASE_GATEWAY}#{value.delete_prefix('ipfs://')}"
      end
      match = value.match(%r{/ipfs/([^/?#]+)})
      return "#{FILEBASE_GATEWAY}#{match[1]}" if match

      value
    end

    def first_non_empty(*values)
      values.find { |v| !v.to_s.strip.empty? }
    end

    def log_warn(message)
      if defined?(Rails) && Rails.respond_to?(:logger) && Rails.logger
        Rails.logger.warn(message)
      end
    end
  end
end

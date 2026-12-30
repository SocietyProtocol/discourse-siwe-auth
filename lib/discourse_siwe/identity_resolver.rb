# frozen_string_literal: true

require 'net/http'
require 'json'
require 'timeout'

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
    # operation name and by the exact canonical text, and it needs a bearer
    # token. This is the registered `Users` document (web3-app-subgraph
    # infra/query-gateway/generated/registry.js); change it only together with
    # the registry. It selects only the fields this resolver reads, and works
    # both for single lookups (`where: { id }`) and batched lookups
    # (`where: { id_in }`, up to MAX_IDS_PER_REQUEST addresses per request).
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
    METADATA_MAX_BYTES = 1024 * 1024
    METADATA_TIMEOUT = 15 # seconds, for the whole download

    def self.resolve(wallet_address)
      new(wallet_address).resolve
    end

    # Resolves many wallet addresses, returning one result per address in the
    # same order (each as resolve would answer it).
    #
    # With the subgraph configured, up to MAX_IDS_PER_REQUEST unique valid
    # addresses go out as one `Users` request with `where: { id_in: [...] }`.
    # When a batch request fails (gateway down, or a gateway whose Users policy
    # does not allow id_in yet), those addresses take the per-address path
    # (`Users` with `where: { id }` and then RPC).
    def self.resolve_many(wallets)
      wallets = wallets.map { |wallet| wallet.to_s.strip.downcase }
      return wallets.map { |wallet| resolve(wallet) } unless batch_lookup?

      results = Array.new(wallets.size)
      batches_of(wallets).each do |indexes, ids|
        rows = fetch_users(ids)
        indexes.each do |i|
          wallet = wallets[i]
          results[i] =
            if rows == LOOKUP_FAILED
              resolve(wallet)
            elsif rows.key?(wallet)
              profile = profile_from_row(rows[wallet])
              if profile
                profile
              else
                rpc = new(wallet).send(:via_rpc)
                rpc.is_a?(Hash) ? rpc : nil
              end
            end
        end
      end
      results
    end

    def self.batch_lookup?
      SiteSetting.siwe_society_enabled &&
        SiteSetting.siwe_identity_resolution_mode == 'subgraph' &&
        !SiteSetting.siwe_society_subgraph_url.to_s.strip.empty?
    end

    # Groups wallet indexes so that each group's distinct valid addresses fit
    # in one request. Returns [[indexes, ids], ...].
    def self.batches_of(wallets)
      batches = []
      indexes = []
      ids = []
      wallets.each_with_index do |wallet, i|
        wanted = wallet.match?(ADDRESS_RE) ? [wallet] : []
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

    def initialize(wallet_address)
      @wallet_address = wallet_address.to_s.strip.downcase
    end

    # Returns { badge_id:, name:, bio:, avatar:, uri: }, nil when the address
    # has no Society profile, or LOOKUP_FAILED when it could not be determined.
    def resolve
      return nil unless SiteSetting.siwe_society_enabled
      return nil unless @wallet_address.match?(ADDRESS_RE)

      if SiteSetting.siwe_identity_resolution_mode == 'subgraph' &&
         !SiteSetting.siwe_society_subgraph_url.to_s.strip.empty?
        subgraph = via_subgraph
        return subgraph if subgraph.is_a?(Hash)

        # Subgraph returned nil (no user or row without profile yet) or
        # LOOKUP_FAILED: try the chain, while preserving LOOKUP_FAILED if the
        # subgraph itself failed and RPC has nothing.
        rpc = via_rpc
        return rpc if rpc.is_a?(Hash)

        subgraph == LOOKUP_FAILED ? LOOKUP_FAILED : nil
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
      # A wallet can have a User row (from another badge) before its profile
      # mint is indexed. Treat that as "not found" so RPC can answer instead of
      # caching a profile-less identity for the stale window.
      profile = data['profile'].is_a?(Hash) ? data['profile'] : {}
      return nil if profile['id'].to_s.strip.empty?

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
      data = post_subgraph(USERS_OPERATION, USERS_QUERY, {
        first: 1,
        skip: 0,
        orderBy: 'name',
        orderDirection: 'asc',
        where: { id: @wallet_address },
      })
      return LOOKUP_FAILED if data == LOOKUP_FAILED

      users = data['users']
      return LOOKUP_FAILED unless users.is_a?(Array)

      row = users.find { |r| r.is_a?(Hash) && r['id'].to_s.downcase == @wallet_address }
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

    # The profile's owner chooses this address, so it goes through Discourse's
    # guarded download: public hosts on the standard port only, no redirects.
    def fetch_metadata(metadata_uri)
      url = normalize_url(metadata_uri)
      return nil unless url&.start_with?('https://')

      file = Timeout.timeout(METADATA_TIMEOUT) do
        FileHelper.download(url, max_file_size: METADATA_MAX_BYTES, tmp_file_name: 'siwe-metadata', read_timeout: 10)
      end
      metadata = JSON.parse(file.read)
      metadata if metadata.is_a?(Hash)
    rescue StandardError
      nil
    ensure
      file&.close!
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

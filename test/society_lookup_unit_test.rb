#!/usr/bin/env ruby
# frozen_string_literal: true

# Unit tests for the Society profile lookup through the query gateway:
# registered `Users` document (single-address `id` and batched `id_in`),
# bearer token, RPC fallback when a row has no profile, and the tri-state
# result (profile / no profile / lookup failed). No network or Discourse needed.
#
# Run: ruby -r./test/support/pure_keccak -rtime test/society_lookup_unit_test.rb

require_relative 'support/pure_keccak'
require 'digest'
require 'json'
require 'time'
require 'minitest/autorun'
require_relative '../lib/discourse_siwe/eth_rpc'
require_relative '../lib/discourse_siwe/identity_resolver'
require_relative '../lib/discourse_siwe/identity_store'

# Minimal SiteSetting stub so this runs outside Discourse.
module SiteSetting
  class << self
    attr_writer :token, :rpc_url

    def siwe_society_enabled
      true
    end

    def siwe_identity_resolution_mode
      'subgraph'
    end

    def siwe_society_subgraph_url
      'http://prod-gateway:8080/graphql'
    end

    def siwe_society_badges_contract
      '0x2313C0cDdc233c92d16c2cfE17DF5fDCcE556763'
    end

    def siwe_society_subgraph_token
      (@token || '')
    end

    def siwe_ethereum_rpc_url
      (@rpc_url || '')
    end
  end
end

# Stands in for Net::HTTP: records requests and replies from a queue.
class FakeHttp
  Response = Struct.new(:code, :body)

  class << self
    attr_accessor :requests, :replies

    def reset(*replies)
      self.requests = []
      self.replies = replies
    end
  end

  attr_writer :use_ssl, :open_timeout, :read_timeout

  def request(req)
    self.class.requests << req
    reply = self.class.replies.shift
    raise reply if reply.is_a?(Exception)

    Response.new(reply[0].to_s, reply[1])
  end
end

module NetHttpStub
  def self.with
    original = Net::HTTP.method(:new)
    Net::HTTP.define_singleton_method(:new) { |*_args| FakeHttp.new }
    yield
  ensure
    Net::HTTP.define_singleton_method(:new, original)
  end
end

class SocietyLookupTest < Minitest::Test
  RESOLVER = DiscourseSiwe::IdentityResolver
  ADDR = '0x' + 'a' * 40
  OTHER = '0x' + 'b' * 40
  FAILED = RESOLVER::LOOKUP_FAILED

  # sha256 of the canonical `Users` document in the query gateway registry
  # (web3-app-subgraph infra/query-gateway/generated/registry.js).
  REGISTERED_USERS_SHA256 = '872dbcc5671c21bbac7219d1d1a0dad4759260953acb408b95928197043c5f2b'

  def setup
    SiteSetting.token = 'x' * 40
    SiteSetting.rpc_url = ''
  end

  def resolve(*replies)
    FakeHttp.reset(*replies)
    NetHttpStub.with { yield }
  end

  def user_row(overrides = {})
    {
      'id' => ADDR,
      'name' => 'Ada',
      'bio' => 'hi',
      'imageUrl' => 'ipfs://bafy',
      'metadata' => { 'name' => 'Meta', 'bio' => 'Meta bio', 'imageUrl' => nil },
      'profile' => { 'id' => '42' },
    }.merge(overrides)
  end

  def users_body(*rows)
    [200, { data: { users: rows } }.to_json]
  end

  def test_query_is_the_registered_users_document
    assert_equal 'Users', RESOLVER::USERS_OPERATION
    assert_equal REGISTERED_USERS_SHA256, Digest::SHA256.hexdigest(RESOLVER::USERS_QUERY.chomp)
  end

  def test_sends_bearer_token_operation_name_and_id_filter
    resolve(users_body(user_row)) do
      RESOLVER.resolve(ADDR.upcase.sub('0X', '0x'))
    end
    assert_equal 1, FakeHttp.requests.size
    req = FakeHttp.requests.first
    assert_equal "Bearer #{'x' * 40}", req['Authorization']
    assert_equal 'application/json', req['Content-Type']

    body = JSON.parse(req.body)
    assert_equal %w[operationName query variables], body.keys.sort
    assert_equal 'Users', body['operationName']
    assert_equal RESOLVER::USERS_QUERY, body['query']
    assert_equal(
      {
        'first' => 1,
        'skip' => 0,
        'orderBy' => 'name',
        'orderDirection' => 'asc',
        'where' => { 'id' => ADDR },
      },
      body['variables']
    )
  end

  def test_omits_authorization_without_a_token
    SiteSetting.token = '  '
    resolve(users_body(user_row)) { RESOLVER.resolve(ADDR) }
    assert_nil FakeHttp.requests.first['Authorization']
  end

  def test_returns_the_profile
    society = resolve(users_body(user_row)) { RESOLVER.resolve(ADDR) }
    assert_equal(
      {
        badge_id: '42',
        name: 'Ada',
        bio: 'hi',
        avatar: 'https://ipfs.filebase.io/ipfs/bafy',
        uri: nil,
      },
      society
    )
  end

  def test_falls_back_to_metadata_fields
    row = user_row(
      'name' => '', 'bio' => nil, 'imageUrl' => nil,
      'metadata' => { 'name' => 'Meta', 'bio' => 'Meta bio', 'imageUrl' => 'https://x.example/a.png' }
    )
    society = resolve(users_body(row)) { RESOLVER.resolve(ADDR) }
    assert_equal '42', society[:badge_id]
    assert_equal 'Meta', society[:name]
    assert_equal 'Meta bio', society[:bio]
    assert_equal 'https://x.example/a.png', society[:avatar]
  end

  def test_row_without_profile_returns_nil_and_falls_back_to_rpc
    assert_nil resolve(users_body(user_row('profile' => nil))) { RESOLVER.resolve(ADDR) }
    assert_nil resolve(users_body(user_row('profile' => { 'id' => '' }))) { RESOLVER.resolve(ADDR) }

    # When RPC has the unindexed profile, resolve returns it instead of nil.
    resolver = RESOLVER.new(ADDR)
    rpc_profile = { badge_id: '99', name: 'OnChain', bio: nil, avatar: nil, uri: 'ipfs://x' }
    resolver.define_singleton_method(:via_rpc) { rpc_profile }
    society = resolve(users_body(user_row('profile' => nil))) { resolver.resolve }
    assert_equal rpc_profile, society
  end

  def test_ignores_a_row_for_another_address
    assert_nil resolve(users_body(user_row('id' => OTHER))) { RESOLVER.resolve(ADDR) }
  end

  def test_unknown_user_is_nil_not_a_failure
    society = resolve(users_body) { RESOLVER.resolve(ADDR) }
    assert_nil society
    assert_equal 1, FakeHttp.requests.size
  end

  def test_gateway_rejection_is_a_failure
    assert_equal FAILED, resolve([401, '{}']) { RESOLVER.resolve(ADDR) }
    assert_equal FAILED, resolve([400, '{}']) { RESOLVER.resolve(ADDR) }
  end

  def test_graphql_errors_are_a_failure
    body = { errors: [{ message: 'boom' }], data: nil }.to_json
    assert_equal FAILED, resolve([200, body]) { RESOLVER.resolve(ADDR) }
  end

  def test_network_error_and_garbage_are_failures
    assert_equal FAILED, resolve(Errno::ECONNREFUSED.new) { RESOLVER.resolve(ADDR) }
    assert_equal FAILED, resolve([200, 'not json']) { RESOLVER.resolve(ADDR) }
    assert_equal FAILED, resolve([200, '{"data":{"users":null}}']) { RESOLVER.resolve(ADDR) }
  end
end

# The batched path: one light `Users` request with where: { id_in } for up to
# 64 wallet addresses at a time.
class SocietyBatchLookupTest < Minitest::Test
  RESOLVER = DiscourseSiwe::IdentityResolver
  FAILED = RESOLVER::LOOKUP_FAILED
  WALLET_A = '0x' + 'a' * 40
  WALLET_B = '0x' + 'b' * 40

  def setup
    SiteSetting.token = 'x' * 40
    SiteSetting.rpc_url = ''
  end

  def run_with(*replies)
    FakeHttp.reset(*replies)
    NetHttpStub.with { yield }
  end

  def row(id, name, profile_id = '7')
    { id: id, name: name, bio: nil, imageUrl: nil, metadata: nil, profile: profile_id && { id: profile_id } }
  end

  def users_body(*rows)
    [200, { data: { users: rows } }.to_json]
  end

  def sent(index = 0)
    JSON.parse(FakeHttp.requests[index].body)
  end

  def addr(n)
    format('0x%040x', n)
  end

  def test_batch_lookup_sends_users_id_in_with_token
    results = run_with(users_body(row(WALLET_B, 'Bob', '9'), row(WALLET_A, 'Ada', '7'))) do
      RESOLVER.resolve_many([WALLET_A.upcase.sub('0X', '0x'), WALLET_B])
    end
    assert_equal 1, FakeHttp.requests.size
    body = sent
    assert_equal 'Users', body['operationName']
    assert_equal RESOLVER::USERS_QUERY, body['query']
    assert_equal [WALLET_A, WALLET_B], body['variables']['where']['id_in']
    assert_equal({ 'first' => 2, 'skip' => 0, 'orderBy' => 'name', 'orderDirection' => 'asc' },
                 body['variables'].reject { |k, _| k == 'where' })
    assert_equal "Bearer #{'x' * 40}", FakeHttp.requests.first['Authorization']
    assert_equal %w[Ada Bob], results.map { |r| r[:name] }
    assert_equal %w[7 9], results.map { |r| r[:badge_id] }
  end

  def test_no_rows_or_profileless_rows_mean_no_profile_not_a_failure
    assert_equal [nil], run_with(users_body) { RESOLVER.resolve_many([WALLET_A]) }
    assert_equal [nil], run_with(users_body(row(WALLET_A, nil, nil))) { RESOLVER.resolve_many([WALLET_A]) }
    assert_equal 1, FakeHttp.requests.size
  end

  def test_many_members_go_out_in_requests_of_at_most_64_ids
    wallets = (1..70).map { |i| addr(i) }
    replies = [users_body(*wallets.first(64).map { |w| row(w, "W#{w[-3..]}") }),
               users_body(*wallets.drop(64).map { |w| row(w, "W#{w[-3..]}") })]
    results = run_with(*replies) { RESOLVER.resolve_many(wallets) }

    assert_equal 2, FakeHttp.requests.size
    first_ids = sent(0)['variables']['where']['id_in']
    second_ids = sent(1)['variables']['where']['id_in']
    assert_equal 64, first_ids.size
    assert_equal 6, second_ids.size
    assert_equal wallets, first_ids + second_ids
    assert(FakeHttp.requests.all? { |r| JSON.parse(r.body)['operationName'] == 'Users' })

    assert_equal 70, results.size
    wallets.each_with_index do |w, i|
      assert_equal "W#{w[-3..]}", results[i][:name]
    end
  end

  def test_duplicate_and_invalid_addresses_are_deduped_and_skipped
    wallets = [WALLET_A, WALLET_B, WALLET_A, 'not-an-address', '']
    results = run_with(users_body(row(WALLET_A, 'Ada'))) { RESOLVER.resolve_many(wallets) }
    assert_equal 1, FakeHttp.requests.size
    assert_equal [WALLET_A, WALLET_B], sent['variables']['where']['id_in']
    assert_equal ['Ada', nil, 'Ada', nil, nil], results.map { |r| r&.dig(:name) }
  end

  def test_a_failed_batch_falls_back_to_single_address_users_lookup
    results = run_with([400, '{"errors":[{"message":"where.id_in is not allowed"}]}'],
                       users_body(row(WALLET_A, 'Ada')),
                       users_body) do
      RESOLVER.resolve_many([WALLET_A, WALLET_B])
    end
    assert_equal 'Ada', results[0][:name]
    assert_nil results[1]
    assert_equal %w[Users Users Users], FakeHttp.requests.map { |r| JSON.parse(r.body)['operationName'] }
    assert_equal({ 'id_in' => [WALLET_A, WALLET_B] }, sent(0)['variables']['where'])
    assert_equal({ 'id' => WALLET_A }, sent(1)['variables']['where'])
    assert_equal({ 'id' => WALLET_B }, sent(2)['variables']['where'])
  end

  def test_only_the_failed_batch_falls_back
    wallets = (1..70).map { |i| addr(i) }
    replies = [users_body(row(addr(1), 'One'))] + [[503, '{}']] + Array.new(6) { users_body }
    results = run_with(*replies) { RESOLVER.resolve_many(wallets) }
    assert_equal 'One', results.first[:name]
    assert_nil results.last
    assert_equal 8, FakeHttp.requests.size
    assert_equal wallets.last(6), FakeHttp.requests.last(6).map { |r| JSON.parse(r.body)['variables']['where']['id'] }
    assert(FakeHttp.requests.all? { |r| JSON.parse(r.body)['operationName'] == 'Users' })
  end

  def test_garbage_batch_responses_fall_back_too
    [[200, 'not json'], [200, '{"data":{"users":null}}'], [200, '{"data":null}'], Errno::ECONNREFUSED.new].each do |bad|
      results = run_with(bad, users_body(row(WALLET_A, 'Ada'))) { RESOLVER.resolve_many([WALLET_A]) }
      assert_equal 'Ada', results.first[:name], "fallback after #{bad.inspect}"
      assert_equal [{ 'id_in' => [WALLET_A] }, { 'id' => WALLET_A }],
                   FakeHttp.requests.map { |r| JSON.parse(r.body)['variables']['where'] }
    end
  end

  def test_batch_and_fallback_both_failing_is_a_failure
    assert_equal [FAILED], run_with([503, '{}'], [503, '{}']) { RESOLVER.resolve_many([WALLET_A]) }
  end

  def test_the_documents_match_the_gateway_registry_when_it_is_available
    registry = File.expand_path('../../web3-app-subgraph/infra/query-gateway/generated/registry.js', __dir__)
    skip 'gateway registry not checked out next to the plugin' unless File.exist?(registry)

    source = File.read(registry)
    text = source[/"Users": Object\.freeze\(\{\s*sha256: "[0-9a-f]+",\s*query: (".*?"),\n/m, 1]
    refute_nil text, 'Users'
    assert_equal JSON.parse(text).strip, RESOLVER::USERS_QUERY.strip, 'Users'

    policy = source[/"Users": Object\.freeze\(\{.*?variablePolicy: Object\.freeze\(\{(.*?)\n    \}\),\n  \}\),/m, 1]
    refute_nil policy
    assert_operator policy[/maxArrayLength: (\d+)/, 1].to_i, :>=, RESOLVER::MAX_IDS_PER_REQUEST
    allowed = policy[/"where": Object\.freeze\(\{.*?allowedKeys: Object\.freeze\((\[.*?\])\)/m, 1]
    assert_includes allowed, '"id"'
    assert_includes allowed, '"id_in"'
  end
end

class StoreSocietyTest < Minitest::Test
  FAILED = DiscourseSiwe::IdentityResolver::LOOKUP_FAILED

  # A plain class rather than Struct: Ruby 3.2+ treats a trailing hash passed
  # to Struct.new as keywords, which broke this stub on the forum's Ruby 3.4.
  FakeUser = Class.new do
    attr_reader :custom_fields

    def initialize(fields)
      @custom_fields = fields
    end
  end

  def user
    FakeUser.new(
      'society_badge_id' => '42', 'society_name' => 'Ada', 'society_avatar' => 'https://a/b.png',
      'society_bio' => 'hi', 'society_resolved_at' => '2026-01-01T00:00:00Z',
    )
  end

  def test_failed_lookup_changes_nothing
    u = user
    refute DiscourseSiwe::IdentityStore.store_society(u, FAILED)
    assert_equal 'Ada', u.custom_fields['society_name']
    assert_equal '42', u.custom_fields['society_badge_id']
    assert_equal '2026-01-01T00:00:00Z', u.custom_fields['society_resolved_at']
  end

  def test_no_profile_clears_the_fields
    u = user
    assert DiscourseSiwe::IdentityStore.store_society(u, nil)
    assert_nil u.custom_fields['society_name']
    refute_equal '2026-01-01T00:00:00Z', u.custom_fields['society_resolved_at']
  end

  def test_successful_lookup_clears_the_failed_attempt_time
    u = user
    u.custom_fields['society_attempted_at'] = '2026-01-02T00:00:00Z'
    assert DiscourseSiwe::IdentityStore.store_society(u, name: 'Ada')
    assert_nil u.custom_fields['society_attempted_at']
  end

  def at(seconds_ago)
    (Time.now.utc - seconds_ago).iso8601
  end

  # A failed lookup used to leave society_resolved_at untouched, so every
  # sign-in looked the member up again. It now holds off the next try.
  def test_a_failed_lookup_is_not_retried_on_every_sign_in
    u = FakeUser.new('society_resolved_at' => at(2 * 86_400))
    assert DiscourseSiwe::IdentityStore.society_stale?(u)

    DiscourseSiwe::IdentityStore.store_society(u, FAILED)
    refute DiscourseSiwe::IdentityStore.society_stale?(u)
    assert_equal at(2 * 86_400), u.custom_fields['society_resolved_at']
  end

  def test_a_new_member_whose_first_lookup_failed_is_also_held_off
    u = FakeUser.new({})
    DiscourseSiwe::IdentityStore.store_society(u, FAILED)
    refute DiscourseSiwe::IdentityStore.society_stale?(u)
  end

  def test_a_failed_lookup_is_retried_after_the_retry_window
    retry_after = DiscourseSiwe::IdentityStore::FAILED_RETRY_SECONDS
    u = FakeUser.new('society_attempted_at' => at(retry_after + 1))
    assert DiscourseSiwe::IdentityStore.society_stale?(u)

    u = FakeUser.new('society_attempted_at' => at(retry_after + 1), 'society_resolved_at' => at(60))
    refute DiscourseSiwe::IdentityStore.society_stale?(u)
  end

  def test_a_successful_lookup_still_lasts_a_day
    u = FakeUser.new({})
    DiscourseSiwe::IdentityStore.store_society(u, nil)
    refute DiscourseSiwe::IdentityStore.society_stale?(u)
    assert DiscourseSiwe::IdentityStore.society_stale?(FakeUser.new('society_resolved_at' => at(86_401)))
    assert DiscourseSiwe::IdentityStore.society_stale?(FakeUser.new('society_resolved_at' => 'garbage'))
  end
end

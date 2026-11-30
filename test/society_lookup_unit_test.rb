#!/usr/bin/env ruby
# frozen_string_literal: true

# Unit tests for the Society profile lookup through the query gateway:
# registered document, bearer token, and the tri-state result (profile / no
# profile / lookup failed). No network or Discourse needed.
#
# Run: ruby test/society_lookup_unit_test.rb

require_relative 'support/pure_keccak'
require 'json'
require 'time'
require 'minitest/autorun'
require_relative '../lib/discourse_siwe/eth_rpc'
require_relative '../lib/discourse_siwe/identity_resolver'
require_relative '../lib/discourse_siwe/identity_store'

# Minimal SiteSetting stub so this runs outside Discourse.
module SiteSetting
  class << self
    attr_writer :token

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
      ''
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

PROFILE_BODY = {
  data: { user: { id: '0xabc', name: 'Ada', bio: 'hi', imageUrl: 'ipfs://bafy', metadata: nil, profile: { id: '42' } } },
}.to_json

class SocietyLookupTest < Minitest::Test
  ADDR = '0x' + 'a' * 40
  OWNER = '0x' + 'b' * 40
  FAILED = DiscourseSiwe::IdentityResolver::LOOKUP_FAILED

  def setup
    SiteSetting.token = 'x' * 40
  end

  def resolve(*replies)
    FakeHttp.reset(*replies)
    NetHttpStub.with { yield }
  end

  def test_query_is_the_registered_user_document
    assert_equal 'User', DiscourseSiwe::IdentityResolver::USER_OPERATION
    assert_match(/\Aquery User\(\$id: ID!\) \{/, DiscourseSiwe::IdentityResolver::USER_QUERY)
  end

  def test_sends_bearer_token_and_operation_name
    resolve([200, PROFILE_BODY]) do
      DiscourseSiwe::IdentityResolver.resolve(ADDR)
    end
    req = FakeHttp.requests.first
    assert_equal "Bearer #{'x' * 40}", req['Authorization']
    body = JSON.parse(req.body)
    assert_equal 'User', body['operationName']
    assert_equal ADDR, body['variables']['id']
  end

  def test_omits_authorization_without_a_token
    SiteSetting.token = ''
    resolve([200, PROFILE_BODY]) { DiscourseSiwe::IdentityResolver.resolve(ADDR) }
    assert_nil FakeHttp.requests.first['Authorization']
  end

  def test_returns_the_profile
    society = resolve([200, PROFILE_BODY]) { DiscourseSiwe::IdentityResolver.resolve(ADDR) }
    assert_equal '42', society[:badge_id]
    assert_equal 'Ada', society[:name]
    assert_equal 'https://ipfs.filebase.io/ipfs/bafy', society[:avatar]
  end

  def test_unknown_user_is_nil_not_a_failure
    society = resolve([200, { data: { user: nil } }.to_json]) { DiscourseSiwe::IdentityResolver.resolve(ADDR) }
    assert_nil society
  end

  def test_gateway_rejection_is_a_failure
    assert_equal FAILED, resolve([401, '{}']) { DiscourseSiwe::IdentityResolver.resolve(ADDR) }
    assert_equal FAILED, resolve([400, '{}']) { DiscourseSiwe::IdentityResolver.resolve(ADDR) }
  end

  def test_graphql_errors_are_a_failure
    body = { errors: [{ message: 'boom' }], data: nil }.to_json
    assert_equal FAILED, resolve([200, body]) { DiscourseSiwe::IdentityResolver.resolve(ADDR) }
  end

  def test_network_error_and_garbage_are_failures
    assert_equal FAILED, resolve(Errno::ECONNREFUSED.new) { DiscourseSiwe::IdentityResolver.resolve(ADDR) }
    assert_equal FAILED, resolve([200, 'not json']) { DiscourseSiwe::IdentityResolver.resolve(ADDR) }
  end

  # The per-address path (resolve_each) is what a failed batch falls back to.
  # A member whose own address has a profile, or who has no owner on record,
  # costs exactly one lookup there, and its answer is final.
  def test_a_wallet_with_a_profile_costs_exactly_one_lookup
    society = resolve([200, PROFILE_BODY]) { DiscourseSiwe::IdentityResolver.resolve(ADDR) }
    assert_equal 'Ada', society[:name]
    assert_equal 1, FakeHttp.requests.size

    society = resolve([200, PROFILE_BODY]) { DiscourseSiwe::IdentityResolver.resolve_each(ADDR, OWNER) }
    assert_equal 'Ada', society[:name]
    assert_equal 1, FakeHttp.requests.size
  end

  def test_no_profile_is_nil_after_exactly_one_lookup
    empty = { data: { user: nil } }.to_json
    society = resolve([200, empty]) { DiscourseSiwe::IdentityResolver.resolve(ADDR) }
    assert_nil society
    assert_equal 1, FakeHttp.requests.size

    society = resolve([200, empty]) { DiscourseSiwe::IdentityResolver.resolve_each(ADDR, nil) }
    assert_nil society
    assert_equal 1, FakeHttp.requests.size
  end

  def test_owner_profile_is_used_when_the_smart_account_has_none
    society = resolve([200, { data: { user: nil } }.to_json], [200, PROFILE_BODY]) do
      DiscourseSiwe::IdentityResolver.resolve_each(ADDR, OWNER)
    end
    assert_equal 'Ada', society[:name]
    assert_equal 2, FakeHttp.requests.size
  end

  def test_no_profile_anywhere_is_nil
    empty = { data: { user: nil } }.to_json
    society = resolve([200, empty], [200, empty]) do
      DiscourseSiwe::IdentityResolver.resolve_each(ADDR, OWNER)
    end
    assert_nil society
  end

  def test_a_failed_owner_lookup_is_not_reported_as_no_profile
    empty = { data: { user: nil } }.to_json
    society = resolve([200, empty], [503, '{}']) do
      DiscourseSiwe::IdentityResolver.resolve_each(ADDR, OWNER)
    end
    assert_equal FAILED, society
  end
end

# The batched path: one light `Users` request with where: { id_in } for the
# wallet and owner addresses of up to 32 members.
class SocietyBatchLookupTest < Minitest::Test
  RESOLVER = DiscourseSiwe::IdentityResolver
  FAILED = RESOLVER::LOOKUP_FAILED
  WALLET = '0x' + 'a' * 40
  OWNER = '0x' + 'b' * 40

  def setup
    SiteSetting.token = 'x' * 40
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

  def test_login_lookup_is_one_users_request_for_wallet_and_owner
    society = run_with(users_body(row(OWNER, 'Owner'), row(WALLET, 'Wallet'))) do
      RESOLVER.resolve_with_owner(WALLET.upcase.sub('0X', '0x'), OWNER)
    end
    assert_equal 1, FakeHttp.requests.size
    body = sent
    assert_equal 'Users', body['operationName']
    assert_equal RESOLVER::USERS_QUERY, body['query']
    assert_equal [WALLET, OWNER], body['variables']['where']['id_in']
    assert_equal({ 'first' => 2, 'skip' => 0, 'orderBy' => 'name', 'orderDirection' => 'asc' },
                 body['variables'].reject { |k, _| k == 'where' })
    assert_equal "Bearer #{'x' * 40}", FakeHttp.requests.first['Authorization']
    # The wallet row wins whatever order the rows come back in.
    assert_equal 'Wallet', society[:name]
    assert_equal '7', society[:badge_id]
  end

  def test_owner_row_is_used_when_the_wallet_has_no_profile
    society = run_with(users_body(row(WALLET, nil, nil), row(OWNER, 'Owner', '9'))) do
      RESOLVER.resolve_with_owner(WALLET, OWNER)
    end
    assert_equal 1, FakeHttp.requests.size
    assert_equal 'Owner', society[:name]
    assert_equal '9', society[:badge_id]

    society = run_with(users_body(row(OWNER, 'Owner'))) { RESOLVER.resolve_with_owner(WALLET, OWNER) }
    assert_equal 'Owner', society[:name]
  end

  def test_no_rows_means_no_profile_not_a_failure
    assert_nil run_with(users_body) { RESOLVER.resolve_with_owner(WALLET, OWNER) }
    assert_nil run_with(users_body(row(WALLET, nil, nil), row(OWNER, '', nil))) { RESOLVER.resolve_with_owner(WALLET, OWNER) }
    assert_equal 1, FakeHttp.requests.size
  end

  def test_without_an_owner_only_the_wallet_is_asked
    run_with(users_body(row(WALLET, 'Wallet'))) { RESOLVER.resolve_with_owner(WALLET, nil) }
    assert_equal [WALLET], sent['variables']['where']['id_in']
    assert_equal 1, sent['variables']['first']

    run_with(users_body(row(WALLET, 'Wallet'))) { RESOLVER.resolve_with_owner(WALLET, WALLET.upcase.sub('0X', '0x')) }
    assert_equal [WALLET], sent['variables']['where']['id_in']
  end

  def test_a_wallet_row_without_a_profile_is_kept_when_there_is_no_owner
    # Same as the per-address path: with no owner to try, the wallet's own
    # (profile-less) row is the answer, so its avatar is still stored.
    lone = row(WALLET, nil, nil).merge(imageUrl: 'https://img/a.png')
    society = run_with(users_body(lone)) { RESOLVER.resolve_with_owner(WALLET, '') }
    assert_equal 'https://img/a.png', society[:avatar]
  end

  def test_many_members_go_out_in_requests_of_at_most_64_ids
    pairs = (1..40).map { |i| [addr(i), addr(1000 + i)] }
    replies = [users_body(*pairs.first(32).map { |w, _| row(w, "W#{w[-3..]}") }),
               users_body(*pairs.drop(32).map { |_, o| row(o, "O#{o[-3..]}") })]
    results = run_with(*replies) { RESOLVER.resolve_many(pairs) }

    assert_equal 2, FakeHttp.requests.size
    first_ids = sent(0)['variables']['where']['id_in']
    second_ids = sent(1)['variables']['where']['id_in']
    assert_equal 64, first_ids.size
    assert_equal 16, second_ids.size
    assert_equal pairs.flatten.sort, (first_ids + second_ids).sort
    assert(FakeHttp.requests.all? { |r| JSON.parse(r.body)['operationName'] == 'Users' })

    assert_equal 40, results.size
    pairs.each_with_index do |(w, o), i|
      expected = i < 32 ? "W#{w[-3..]}" : "O#{o[-3..]}"
      assert_equal expected, results[i][:name]
    end
  end

  def test_shared_and_invalid_addresses_are_not_sent
    pairs = [[WALLET, OWNER], [OWNER, nil], ['not-an-address', OWNER]]
    results = run_with(users_body(row(OWNER, 'Owner'))) { RESOLVER.resolve_many(pairs) }
    assert_equal 1, FakeHttp.requests.size
    assert_equal [WALLET, OWNER], sent['variables']['where']['id_in']
    assert_equal %w[Owner Owner Owner], results.map { |r| r[:name] }
  end

  def test_a_failed_batch_falls_back_to_the_per_address_path
    user_body = ->(name) { [200, { data: { user: name && { id: OWNER, name: name, profile: { id: '3' } } } }.to_json] }
    society = run_with([400, '{"errors":[{"message":"where.id_in is not allowed"}]}'],
                       user_body.call(nil), user_body.call('Owner')) do
      RESOLVER.resolve_with_owner(WALLET, OWNER)
    end
    assert_equal 'Owner', society[:name]
    assert_equal %w[Users User User], FakeHttp.requests.map { |r| JSON.parse(r.body)['operationName'] }
    assert_equal [WALLET, OWNER], FakeHttp.requests.drop(1).map { |r| JSON.parse(r.body)['variables']['id'] }
  end

  def test_only_the_failed_batch_falls_back
    # No owners: 70 wallets are a batch of 64 and a batch of 6.
    pairs = (1..70).map { |i| [addr(i), nil] }
    user_reply = [200, { data: { user: nil } }.to_json]
    replies = [users_body(row(addr(1), 'One'))] + [[503, '{}']] + Array.new(6) { user_reply }
    results = run_with(*replies) { RESOLVER.resolve_many(pairs) }
    assert_equal 'One', results.first[:name]
    assert_nil results.last
    assert_equal 8, FakeHttp.requests.size
    assert_equal pairs.last(6).map(&:first), FakeHttp.requests.last(6).map { |r| JSON.parse(r.body)['variables']['id'] }
    assert_equal ['Users', 'Users'] + Array.new(6, 'User'),
                 FakeHttp.requests.map { |r| JSON.parse(r.body)['operationName'] }
  end

  def test_garbage_batch_responses_fall_back_too
    [[200, 'not json'], [200, '{"data":{"users":null}}'], [200, '{"data":null}'], Errno::ECONNREFUSED.new].each do |bad|
      society = run_with(bad, [200, PROFILE_BODY]) { RESOLVER.resolve_with_owner(WALLET, nil) }
      assert_equal 'Ada', society[:name], "fallback after #{bad.inspect}"
      assert_equal %w[Users User], FakeHttp.requests.map { |r| JSON.parse(r.body)['operationName'] }
    end
  end

  def test_batch_and_fallback_both_failing_is_a_failure
    assert_equal FAILED, run_with([503, '{}'], [503, '{}'], [503, '{}']) { RESOLVER.resolve_with_owner(WALLET, OWNER) }
  end

  def test_the_documents_match_the_gateway_registry_when_it_is_available
    registry = File.expand_path('../../web3-app-subgraph/infra/query-gateway/generated/registry.js', __dir__)
    skip 'gateway registry not checked out next to the plugin' unless File.exist?(registry)

    source = File.read(registry)
    %w[User Users].each do |name|
      text = source[/"#{name}": Object\.freeze\(\{\s*sha256: "[0-9a-f]+",\s*query: (".*?"),\n/m, 1]
      refute_nil text, name
      constant = name == 'User' ? RESOLVER::USER_QUERY : RESOLVER::USERS_QUERY
      assert_equal JSON.parse(text).strip, constant.strip, name
    end

    policy = source[/"Users": Object\.freeze\(\{.*?variablePolicy: Object\.freeze\(\{(.*?)\n    \}\),\n  \}\),/m, 1]
    refute_nil policy
    assert_operator policy[/maxArrayLength: (\d+)/, 1].to_i, :>=, RESOLVER::MAX_IDS_PER_REQUEST
    assert_includes policy[/"where": Object\.freeze\(\{.*?allowedKeys: Object\.freeze\((\[.*?\])\)/m, 1], '"id_in"'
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

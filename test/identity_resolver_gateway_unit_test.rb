#!/usr/bin/env ruby
# frozen_string_literal: true

# Unit tests for the Society subgraph lookup sent through the query gateway.
# No network needed: Net::HTTP is replaced by a recording fake.
#
# Run: ruby test/identity_resolver_gateway_unit_test.rb

$LOAD_PATH.unshift(*Dir[File.join(__dir__, '..', 'gems/*/gems/keccak-*/lib')])

require 'minitest/autorun'
require 'digest'
require 'json'
require 'ostruct'

unless defined?(SiteSetting)
  SiteSetting = OpenStruct.new
end

require_relative '../lib/discourse_siwe/eth_rpc'
require_relative '../lib/discourse_siwe/identity_resolver'

class IdentityResolverGatewayTest < Minitest::Test
  WALLET = '0xAbCdEf0123456789aBcDeF0123456789AbCdEf01'

  # sha256 of the canonical `Users` document in the production gateway
  # registry (web3-app-subgraph main, infra/query-gateway/generated/registry.js).
  REGISTERED_USERS_SHA256 = '872dbcc5671c21bbac7219d1d1a0dad4759260953acb408b95928197043c5f2b'

  FakeResponse = Struct.new(:code, :body)

  class FakeHttp
    attr_accessor :use_ssl, :open_timeout, :read_timeout
    attr_reader :requests

    def initialize(response)
      @response = response
      @requests = []
    end

    def request(req)
      @requests << req
      @response
    end
  end

  def setup
    SiteSetting.siwe_society_enabled = true
    SiteSetting.siwe_identity_resolution_mode = 'subgraph'
    SiteSetting.siwe_society_subgraph_url = 'https://gateway.example/graphql'
    SiteSetting.siwe_society_subgraph_token = 'test-token'
    @original_new = Net::HTTP.method(:new)
  end

  def teardown
    original = @original_new
    Net::HTTP.define_singleton_method(:new) { |*args, **kw| original.call(*args, **kw) }
  end

  def with_response(code, body)
    fake = FakeHttp.new(FakeResponse.new(code.to_s, body.is_a?(String) ? body : body.to_json))
    Net::HTTP.define_singleton_method(:new) { |*_args, **_kw| fake }
    result = DiscourseSiwe::IdentityResolver.new(WALLET).send(:via_subgraph)
    [result, fake]
  end

  def user_row(overrides = {})
    {
      'id' => WALLET.downcase,
      'name' => 'Ada',
      'bio' => 'Builder',
      'imageUrl' => 'ipfs://bafyavatar',
      'metadata' => { 'name' => 'Meta', 'bio' => 'Meta bio', 'imageUrl' => nil },
      'profile' => { 'id' => '42' },
    }.merge(overrides)
  end

  def test_query_is_the_registered_users_document
    assert_equal 'Users', DiscourseSiwe::IdentityResolver::USER_OPERATION
    assert_equal REGISTERED_USERS_SHA256,
                 Digest::SHA256.hexdigest(DiscourseSiwe::IdentityResolver::USER_QUERY.chomp)
  end

  def test_sends_persisted_operation_with_token_and_id_filter
    _result, fake = with_response(200, { data: { users: [user_row] } })

    assert_equal 1, fake.requests.length
    req = fake.requests.first
    assert_equal '/graphql', req.path
    assert_equal 'Bearer test-token', req['Authorization']
    assert_equal 'application/json', req['Content-Type']

    payload = JSON.parse(req.body)
    assert_equal %w[operationName query variables], payload.keys.sort
    assert_equal 'Users', payload['operationName']
    assert_equal DiscourseSiwe::IdentityResolver::USER_QUERY, payload['query']
    assert_equal(
      {
        'first' => 1,
        'skip' => 0,
        'orderBy' => 'name',
        'orderDirection' => 'asc',
        'where' => { 'id' => WALLET.downcase },
      },
      payload['variables']
    )
  end

  def test_omits_authorization_without_token
    SiteSetting.siwe_society_subgraph_token = '  '
    _result, fake = with_response(200, { data: { users: [] } })
    assert_nil fake.requests.first['Authorization']
  end

  def test_maps_the_user_row
    result, _fake = with_response(200, { data: { users: [user_row] } })
    assert_equal(
      {
        badge_id: '42',
        name: 'Ada',
        bio: 'Builder',
        avatar: 'https://ipfs.filebase.io/ipfs/bafyavatar',
        uri: nil,
      },
      result
    )
  end

  def test_falls_back_to_metadata_fields
    row = user_row('name' => '', 'bio' => nil, 'imageUrl' => nil,
                   'metadata' => { 'name' => 'Meta', 'bio' => 'Meta bio', 'imageUrl' => 'https://x.example/a.png' })
    result, _fake = with_response(200, { data: { users: [row] } })
    assert_equal '42', result[:badge_id]
    assert_equal 'Meta', result[:name]
    assert_equal 'Meta bio', result[:bio]
    assert_equal 'https://x.example/a.png', result[:avatar]
  end

  def test_row_without_profile_returns_nil_so_rpc_takes_over
    result, _fake = with_response(200, { data: { users: [user_row('profile' => nil)] } })
    assert_nil result
    result, _fake = with_response(200, { data: { users: [user_row('profile' => { 'id' => '' })] } })
    assert_nil result
  end

  def test_unknown_user_returns_nil
    result, _fake = with_response(200, { data: { users: [] } })
    assert_nil result
  end

  def test_ignores_a_row_for_another_address
    result, _fake = with_response(200, { data: { users: [user_row('id' => '0x' + 'b' * 40)] } })
    assert_nil result
  end

  def test_rejected_request_returns_nil_so_rpc_takes_over
    result, _fake = with_response(401, { errors: [{ message: 'Unauthorized' }] })
    assert_nil result
  end

  def test_graphql_errors_return_nil
    result, _fake = with_response(200, { errors: [{ message: 'Unsupported query' }], data: nil })
    assert_nil result
  end
end

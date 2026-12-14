# frozen_string_literal: true

require "test_helper"

class Onchain::XrplAdapterTest < ActiveSupport::TestCase
  # The ledger's genesis account.
  ADDRESS = "rHb9CJAWyB4rj91VRWn96DkukG4bwdtyTh"

  setup do
    @adapter = Onchain::Chains.adapter_for(Onchain::Chains::XRP)
  end

  test "accepts checksummed classic addresses" do
    [ ADDRESS, "rrrrrrrrrrrrrrrrrrrrrhoLvTp", " #{ADDRESS} " ].each do |address|
      assert @adapter.valid_address?(address), "#{address.inspect} should be accepted"
    end
  end

  test "rejects malformed addresses and other chains' addresses" do
    [
      "",
      "rHb9CJAWyB4rj91VRWn96DkukG4bwdtyTi",                  # bad checksum
      "XV5sbjUmgPpvXv4ixFWZ5ptAYZ6PD28Sq49uo34VyjnmK5H",     # X-address
      "1A1zP1eP5QGefi2DMPTfTL5SLmv7DivfNa",                  # Bitcoin
      "0xd8dA6BF26964aF9D7eEd9e03E53415D37aA96045"
    ].each do |address|
      assert_not @adapter.valid_address?(address), "#{address.inspect} should be rejected"
    end
  end

  # Solana's Base58 shape also fits an r-address, as it does a Bitcoin one;
  # chain detection asks the Solana node, which rejects it.
  test "the XRP Ledger claims an r-address" do
    assert_includes Onchain::Chains.matching(ADDRESS).map(&:key), Onchain::Chains::XRP
  end

  test "balance is read in drops and reported in XRP" do
    stub_rpc({ "account_data" => { "Balance" => "25123456" }, "status" => "success" })

    asset = @adapter.fetch_snapshot(ADDRESS).assets.sole

    assert asset.native?
    assert_equal "XRP", asset.symbol
    assert_equal BigDecimal("25.123456"), asset.quantity
  end

  test "an account that was never funded holds nothing" do
    stub_rpc({ "error" => "actNotFound", "status" => "error" })

    assert_equal 0, @adapter.fetch_snapshot(ADDRESS).assets.sole.quantity
  end

  test "a node that keeps throttling is reported as rate limited" do
    Provider::XrplRpc.any_instance.stubs(:sleep)
    stub_request(:post, Provider::XrplRpc.base_url).to_return(status: 429)

    assert_raises(Onchain::Chains::RateLimitedError) { @adapter.fetch_snapshot(ADDRESS) }
  end

  private
    def stub_rpc(result)
      stub_request(:post, Provider::XrplRpc.base_url)
        .with(body: hash_including("method" => "account_info"))
        .to_return(status: 200, body: { "result" => result }.to_json, headers: { "Content-Type" => "application/json" })
    end
end

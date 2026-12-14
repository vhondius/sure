# frozen_string_literal: true

require "test_helper"

class Onchain::CustomChainsTest < ActiveSupport::TestCase
  EVM = { family: "evm", key: "linea", symbol: "eth", name: "Ethereum", explorer_url: "https://explorer.linea.build/" }.freeze
  COSMOS = { family: "cosmos", key: "akash", symbol: "AKT", prefix: "akash", denom: "uakt", decimals: "6", rest_url: "https://akash-rest.example.com" }.freeze

  setup { Setting.custom_onchain_chains = "[]" }
  teardown { Setting.custom_onchain_chains = "[]" }

  test "an added EVM network is a chain like any built-in one" do
    stub_blockscout

    Onchain::CustomChains.add!(EVM)

    definition = Onchain::Chains.find!("linea")
    assert_equal "ETH", definition.native.symbol
    assert_equal "erc20", definition.token_kind
    assert_equal "https://explorer.linea.build", definition.adapter.explorer_url
    assert_includes Onchain::Chains.matching("0xd8dA6BF26964aF9D7eEd9e03E53415D37aA96045").map(&:key), "linea"
  end

  test "an added Cosmos chain claims its own address prefix" do
    stub_request(:get, "https://akash-rest.example.com/cosmos/base/tendermint/v1beta1/node_info")
      .to_return(status: 200, body: { default_node_info: { network: "akashnet-2" } }.to_json, headers: { "Content-Type" => "application/json" })

    Onchain::CustomChains.add!(COSMOS)

    assert_equal [ "akash" ], Onchain::Chains.matching("akash1qypqxpq9qcrsszg2pvxq6rs0zqg3yyc5lzv7xu").map(&:key)
    assert_equal 6, Onchain::Chains.find!("akash").native.decimals
  end

  test "a built-in key cannot be taken" do
    error = assert_raises(Onchain::CustomChains::Invalid) { Onchain::CustomChains.add!(EVM.merge(key: "ethereum")) }
    assert_match "already exists", error.message
  end

  test "an endpoint that does not answer is refused and nothing is stored" do
    stub_request(:get, %r{explorer\.linea\.build}).to_return(status: 500)

    assert_raises(Onchain::CustomChains::Invalid) { Onchain::CustomChains.add!(EVM) }
    assert_not Onchain::Chains.exists?("linea")
  end

  test "plain http is refused" do
    assert_raises(Onchain::CustomChains::Invalid) { Onchain::CustomChains.add!(EVM.merge(explorer_url: "http://explorer.linea.build")) }
  end

  test "removing a network still in use is refused" do
    stub_blockscout
    Onchain::CustomChains.add!(EVM)
    OnchainWalletAccount.stubs(:where).with(chain: "linea").returns(stub(exists?: true))

    assert_raises(Onchain::CustomChains::InUse) { Onchain::CustomChains.remove!("linea") }
    assert Onchain::Chains.exists?("linea")
  end

  private
    def stub_blockscout
      stub_request(:get, %r{explorer\.linea\.build/api/v2/addresses/0x0{40}})
        .to_return(status: 200, body: { coin_balance: "1", has_tokens: true, has_token_transfers: true }.to_json, headers: { "Content-Type" => "application/json" })
    end
end

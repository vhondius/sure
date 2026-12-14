# frozen_string_literal: true

require "test_helper"

class CoinbaseItem::ImporterTest < ActiveSupport::TestCase
  setup do
    families(:dylan_family).update!(currency: "EUR")
    @item = CoinbaseItem.create!(
      family: families(:dylan_family),
      name: "Coinbase",
      api_key: "key",
      api_secret: "secret"
    )
  end

  test "combines every wallet into one account with an asset per balance" do
    provider = mock("coinbase provider")
    provider.stubs(:get_spot_price).with("BTC-EUR").returns({ "amount" => "50000" })
    provider.expects(:get_accounts).returns([ btc_account_payload("0.5"), zero_balance_account_payload, eur_wallet_payload ])
    provider.expects(:get_transactions).with("cb_btc_123").returns([ { "id" => "txn_btc" } ])
    provider.expects(:get_transactions).with("cb_eth_zero").returns([ { "id" => "txn_eth" } ])

    result = CoinbaseItem::Importer.new(@item, coinbase_provider: provider).import

    assert result[:success]
    assert_equal [ "combined" ], @item.coinbase_accounts.pluck(:account_id)
    account = @item.coinbase_accounts.first
    assert_equal "EUR", account.currency
    assert_equal BigDecimal("25020"), account.current_balance
    assets = account.raw_payload["assets"].index_by { |asset| asset["symbol"] }
    assert_equal %w[BTC EUR], assets.keys.sort
    assert_equal "25000.0", assets["BTC"]["amount"]
    assert assets["EUR"]["fiat"]
    # The zero-balance wallet still contributes its history.
    assert_equal %w[txn_btc txn_eth], account.raw_transactions_payload["transactions"].map { |t| t["id"] }.sort
  end

  test "keeps an eighteen-decimal balance exactly" do
    provider = mock("coinbase provider")
    provider.stubs(:get_spot_price).returns({ "amount" => "50000" })
    provider.expects(:get_accounts).returns([ btc_account_payload("0.000000000000000148") ])
    provider.expects(:get_transactions).returns([])

    CoinbaseItem::Importer.new(@item, coinbase_provider: provider).import

    asset = @item.coinbase_accounts.first.raw_payload["assets"].first
    assert_equal BigDecimal("0.000000000000000148"), asset["balance"].to_d
  end

  test "leaves a wallet without a price out of the value instead of guessing" do
    provider = mock("coinbase provider")
    provider.stubs(:get_spot_price).returns(nil)
    provider.expects(:get_accounts).returns([ btc_account_payload("0.5") ])
    provider.expects(:get_transactions).returns([])

    CoinbaseItem::Importer.new(@item, coinbase_provider: provider).import

    account = @item.coinbase_accounts.first
    assert_nil account.raw_payload["assets"].first["amount"]
    assert_equal 0, account.current_balance
  end

  test "fails the import and records it when the wallet list comes back incomplete" do
    provider = mock("coinbase provider")
    provider.expects(:get_accounts)
      .raises(Provider::Coinbase::PartialResultError.new("Coinbase repeated a pagination cursor", [ btc_account_payload ]))
    provider.expects(:get_transactions).never

    assert_difference -> { DebugLogEntry.where(provider_key: "coinbase", category: "provider_sync_error").count }, 1 do
      assert_raises(Provider::Coinbase::PartialResultError) do
        CoinbaseItem::Importer.new(@item, coinbase_provider: provider).import
      end
    end
    assert_empty @item.coinbase_accounts
  end

  test "still saves balances when a transactions fetch is rate limited" do
    provider = mock("coinbase provider")
    provider.stubs(:get_spot_price).returns({ "amount" => "50000" })
    provider.expects(:get_accounts).returns([ btc_account_payload("0.5") ])
    provider.expects(:get_transactions).raises(Provider::Coinbase::RateLimitError, "Rate limit exceeded")

    result = CoinbaseItem::Importer.new(@item, coinbase_provider: provider).import

    assert result[:success]
    account = @item.coinbase_accounts.first
    assert_equal BigDecimal("25000"), account.current_balance
    assert account.raw_transactions_payload["truncated"]
  end

  test "merges a rate-limited partial fetch into the stored history by id" do
    @item.coinbase_accounts.create!(
      account_id: "combined", name: "Coinbase", currency: "EUR", current_balance: 0,
      raw_transactions_payload: { "transactions" => [ { "id" => "txn_a" }, { "id" => "txn_b" } ] }
    )
    provider = mock("coinbase provider")
    provider.stubs(:get_spot_price).returns({ "amount" => "50000" })
    provider.expects(:get_accounts).returns([ btc_account_payload ])
    provider.expects(:get_transactions)
      .raises(Provider::Coinbase::PartialResultError.new("Rate limit exceeded", [ { "id" => "txn_new" } ]))

    CoinbaseItem::Importer.new(@item, coinbase_provider: provider).import

    stored = @item.coinbase_accounts.first.raw_transactions_payload
    assert_equal %w[txn_a txn_b txn_new], stored["transactions"].map { |t| t["id"] }.sort
    assert stored["truncated"]
  end

  test "replaces per-wallet accounts and unlinks their Sure accounts" do
    old = @item.coinbase_accounts.create!(account_id: "cb_btc_123", name: "BTC Wallet", currency: "BTC", current_balance: 1)
    sure_account = @item.family.accounts.create!(
      name: "Coinbase BTC", balance: 0, currency: "EUR", accountable: Crypto.create!(subtype: "exchange")
    )
    AccountProvider.create!(account: sure_account, provider: old)

    provider = mock("coinbase provider")
    provider.stubs(:get_spot_price).returns({ "amount" => "50000" })
    provider.expects(:get_accounts).returns([ btc_account_payload ])
    provider.expects(:get_transactions).returns([])

    CoinbaseItem::Importer.new(@item, coinbase_provider: provider).import

    assert_equal [ "combined" ], @item.coinbase_accounts.pluck(:account_id)
    assert sure_account.reload.account_providers.empty?
  end

  test "quantity columns preserve sixteen integer and eighteen fractional digits" do
    assert_quantity_precision CoinbaseAccount, "current_balance", nullable: true
    assert_quantity_precision Holding, "qty", nullable: false
    assert_quantity_precision Trade, "qty", nullable: true
  end

  private

    def btc_account_payload(amount = "0.000000000000000148")
      {
        "id" => "cb_btc_123",
        "name" => "BTC Wallet",
        "type" => "wallet",
        "status" => "active",
        "balance" => { "amount" => amount, "currency" => "BTC" },
        "currency" => { "code" => "BTC", "name" => "Bitcoin", "type" => "crypto" }
      }
    end

    def zero_balance_account_payload
      {
        "id" => "cb_eth_zero",
        "name" => "ETH Wallet",
        "type" => "wallet",
        "status" => "active",
        "balance" => { "amount" => "0", "currency" => "ETH" },
        "currency" => { "code" => "ETH", "name" => "Ethereum", "type" => "crypto" }
      }
    end

    def eur_wallet_payload
      {
        "id" => "cb_eur",
        "name" => "EUR Wallet",
        "type" => "fiat",
        "status" => "active",
        "balance" => { "amount" => "20", "currency" => "EUR" },
        "currency" => { "code" => "EUR", "name" => "Euro", "type" => "fiat" }
      }
    end

    def assert_quantity_precision(model, column_name, nullable:)
      column = model.columns_hash.fetch(column_name)

      assert_equal 34, column.precision
      assert_equal 18, column.scale
      assert_equal nullable, column.null
    end
end

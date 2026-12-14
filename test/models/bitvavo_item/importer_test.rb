# frozen_string_literal: true

require "test_helper"

class BitvavoItem::ImporterTest < ActiveSupport::TestCase
  setup do
    @item = BitvavoItem.create!(family: families(:dylan_family), name: "Bitvavo", api_key: "k", api_secret: "s")
    @provider = mock
    @provider.stubs(:get_ticker_prices).returns([
      { "market" => "BTC-EUR", "price" => "40000" },
      { "market" => "ETH-EUR", "price" => "2000.5" },
      { "market" => "BTC-USDC", "price" => "1" }
    ])
    @provider.stubs(:get_account_history).returns({ "items" => [], "currentPage" => 1, "totalPages" => 1 })
  end

  test "values each balance, reserved part included, at its EUR market" do
    @provider.stubs(:get_balances).returns([
      { "symbol" => "BTC", "available" => "0.5", "inOrder" => "0.25" },
      { "symbol" => "EUR", "available" => "100", "inOrder" => "0" },
      { "symbol" => "ETH", "available" => "0", "inOrder" => "0" }
    ])

    import

    account = @item.bitvavo_accounts.find_by!(account_id: "combined")
    assert_equal BigDecimal("30100"), account.current_balance
    assert_equal %w[BTC EUR], account.raw_payload["assets"].map { |asset| asset["symbol"] }
    assert_equal "EUR", account.currency
  end

  test "a coin without a EUR market is reported and left out, not guessed" do
    @provider.stubs(:get_balances).returns([ { "symbol" => "OBSCURE", "available" => "10", "inOrder" => "0" } ])

    assert_difference -> { DebugLogEntry.count }, 1 do
      import
    end

    account = @item.bitvavo_accounts.find_by!(account_id: "combined")
    assert_equal 0, account.current_balance
    assert_equal [ "OBSCURE" ], account.extra.dig("bitvavo", "missing_prices")
  end

  test "reads every history page and keeps each transaction once" do
    @provider.stubs(:get_balances).returns([])
    @provider.expects(:get_account_history).with(page: 1, from_date: nil).returns({ "items" => [ { "transactionId" => "a" }, { "transactionId" => "b" } ], "currentPage" => 1, "totalPages" => 2 })
    @provider.expects(:get_account_history).with(page: 2, from_date: nil).returns({ "items" => [ { "transactionId" => "b" }, { "transactionId" => "c" } ], "currentPage" => 2, "totalPages" => 2 })

    import

    assert_equal %w[a b c], @item.bitvavo_accounts.sole.raw_transactions_payload["history"].map { |item| item["transactionId"] }
  end

  test "a key without the View permission marks the connection for reconnection" do
    @provider.stubs(:get_balances).raises(Provider::Bitvavo::PermissionError, "No View access")

    assert_raises(Provider::Bitvavo::PermissionError) { import }
    assert @item.reload.requires_update?
  end

  private
    def import
      BitvavoItem::Importer.new(@item, bitvavo_provider: @provider).import
    end
end

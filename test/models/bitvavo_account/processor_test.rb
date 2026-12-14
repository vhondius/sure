# frozen_string_literal: true

require "test_helper"

class BitvavoAccount::ProcessorTest < ActiveSupport::TestCase
  setup do
    @family = families(:dylan_family)
    @family.update!(currency: "EUR")
    @item = BitvavoItem.create!(family: @family, name: "Bitvavo", api_key: "k", api_secret: "s")
    @bitvavo_account = @item.bitvavo_accounts.create!(
      name: "Bitvavo", account_id: "combined", account_type: "combined", currency: "EUR", current_balance: 1000,
      raw_payload: { "assets" => [] },
      raw_transactions_payload: { "history" => [
        tx("buy-1", "buy", "2026-01-02T10:00:00.000Z", sent: [ "EUR", "100" ], received: [ "BTC", "0.001" ], fee: [ "EUR", "0.25" ]),
        tx("sell-1", "sell", "2026-01-03T10:00:00.000Z", sent: [ "BTC", "0.002" ], received: [ "EUR", "220" ], fee: [ "BTC", "0.00001" ]),
        tx("dep-1", "deposit", "2026-01-04T10:00:00.000Z", received: [ "EUR", "300" ]),
        tx("wd-1", "withdrawal", "2026-01-05T10:00:00.000Z", sent: [ "BTC", "0.001" ]),
        tx("stake-1", "staking", "2026-01-06T10:00:00.000Z", received: [ "BTC", "0.0001" ]),
        tx("conv-1", "convert_buy", "2026-01-07T10:00:00.000Z", sent: [ "BTC", "0.01" ], received: [ "ETH", "0.2" ]),
        tx("int-1", "internal_transfer", "2026-01-08T10:00:00.000Z", received: [ "BTC", "0.01" ])
      ] }
    )
    @account = Account.create!(family: @family, name: "Bitvavo", balance: 0, currency: "EUR", accountable: Crypto.create!(subtype: "exchange"))
    AccountProvider.create!(account: @account, provider: @bitvavo_account)

    @security = Security.create!(ticker: "CRYPTO:BTC", name: "BTC", exchange_operating_mic: "BNCE", offline: true)
    Security::Price.create!(security: @security, date: Date.new(2026, 1, 5), price: 90_000, currency: "EUR")
    Security::Price.create!(security: @security, date: Date.new(2026, 1, 6), price: 95_000, currency: "EUR")
    BitvavoAccount::SecurityResolver.stubs(:resolve).with("BTC").returns(@security)
    BitvavoAccount::HoldingsProcessor.any_instance.stubs(:process).returns(nil)
  end

  test "imports trades, movements, rewards and fees, and reports what it skipped" do
    result = nil
    assert_difference -> { DebugLogEntry.where(level: "info").count }, 1 do
      result = BitvavoAccount::Processor.new(@bitvavo_account).process
    end

    assert result[:success], result[:failures].inspect
    assert_equal 1000, @account.reload.balance

    buy = trade("bitvavo_buy-1")
    assert_equal BigDecimal("0.001"), buy.qty
    assert_equal 100, buy.entry.amount
    assert_equal 100_000, buy.price

    sell = trade("bitvavo_sell-1")
    assert_equal BigDecimal("-0.002"), sell.qty
    assert_equal(-220, sell.entry.amount)

    assert_equal BigDecimal("0.25"), entry("bitvavo_fee_buy-1").amount
    assert_equal BigDecimal("1.1"), entry("bitvavo_fee_sell-1").amount # 0.00001 BTC at the sell's own 110,000 EUR

    assert_equal(-300, entry("bitvavo_dep-1").amount)
    assert_equal 90, entry("bitvavo_wd-1").amount
    assert_equal(-9.5, entry("bitvavo_stake-1").amount)
    assert_equal "Interest", entry("bitvavo_stake-1").entryable.investment_activity_label

    assert_nil @account.entries.find_by(external_id: "bitvavo_conv-1")
    assert_nil @account.entries.find_by(external_id: "bitvavo_int-1")
  end

  test "processing twice does not duplicate anything" do
    BitvavoAccount::Processor.new(@bitvavo_account).process

    assert_no_difference -> { @account.entries.count } do
      BitvavoAccount::Processor.new(@bitvavo_account).process
    end
  end

  private
    def tx(id, type, at, sent: [ nil, nil ], received: [ nil, nil ], fee: [ nil, nil ])
      {
        "transactionId" => id, "type" => type, "executedAt" => at,
        "sentCurrency" => sent[0], "sentAmount" => sent[1],
        "receivedCurrency" => received[0], "receivedAmount" => received[1],
        "feesCurrency" => fee[0], "feesAmount" => fee[1]
      }.compact
    end

    def entry(external_id)
      @account.entries.find_by!(external_id: external_id, source: "bitvavo")
    end

    def trade(external_id)
      entry(external_id).entryable
    end
end

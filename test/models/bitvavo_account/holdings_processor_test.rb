# frozen_string_literal: true

require "test_helper"

class BitvavoAccount::HoldingsProcessorTest < ActiveSupport::TestCase
  setup do
    @family = families(:dylan_family)
    @family.update!(currency: "EUR")
    @item = BitvavoItem.create!(family: @family, name: "Bitvavo", api_key: "k", api_secret: "s")
    @bitvavo_account = @item.bitvavo_accounts.create!(
      name: "Bitvavo",
      account_id: "combined",
      account_type: "combined",
      currency: "EUR",
      current_balance: 0,
      raw_payload: { "assets" => [] }
    )
    @account = Account.create!(
      family: @family,
      name: "Bitvavo",
      balance: 0,
      currency: "EUR",
      accountable: Crypto.create!(subtype: "exchange")
    )
    @account_provider = AccountProvider.create!(account: @account, provider: @bitvavo_account)
    @security = Security.create!(ticker: "CRYPTO:BTC", name: "BTC", exchange_operating_mic: "XCSO", offline: true)
  end

  test "marks provider holdings absent from latest snapshot as zero on current date" do
    @account.holdings.create!(
      security: @security,
      provider_security: @security,
      qty: 0.5,
      amount: 50_000,
      currency: "EUR",
      date: Date.current - 1.day,
      price: 100_000,
      account_provider_id: @account_provider.id,
      external_id: "bitvavo_BTC_spot_#{Date.current - 1.day}"
    )

    assert_difference -> { @account.holdings.where(account_provider_id: @account_provider.id).count }, 1 do
      BitvavoAccount::HoldingsProcessor.new(@bitvavo_account).process
    end

    zero_holding = @account.holdings.find_by!(
      account_provider_id: @account_provider.id,
      security: @security,
      date: Date.current
    )
    assert_equal 0.to_d, zero_holding.qty
    assert_equal 0.to_d, zero_holding.amount
    assert_empty @account.current_holdings
  end

  test "preserves an eight-decimal asset quantity from the balance snapshot" do
    @bitvavo_account.update!(raw_payload: {
      "assets" => [
        {
          "symbol" => "BTC",
          "balance" => "0.00014884",
          "amount_eur" => "14.884",
          "price_eur" => "100000",
          "source" => "spot"
        }
      ]
    })
    BitvavoAccount::SecurityResolver.stubs(:resolve).with("BTC").returns(@security)

    result = BitvavoAccount::HoldingsProcessor.new(@bitvavo_account).process

    assert_equal true, result[:success], result.inspect
    holding = @account.holdings.find_by!(security: @security, date: Date.current)
    assert_equal BigDecimal("0.00014884"), holding.qty
    assert_equal BigDecimal("14.884"), holding.amount
  end

  test "returns a failure and captures diagnostics when a holding cannot be imported" do
    @bitvavo_account.update!(raw_payload: {
      "assets" => [
        { "symbol" => "BTC", "balance" => "0.1", "amount_eur" => "1000", "price_eur" => "100000" }
      ]
    })
    BitvavoAccount::SecurityResolver.stubs(:resolve).with("BTC").returns(@security)
    Account::ProviderImportAdapter.any_instance.stubs(:import_holding).raises(StandardError, "holding import failed")
    DebugLogEntry.expects(:capture).with(has_entries(
      category: "provider_sync_error",
      level: "error",
      provider_key: "bitvavo",
      family: @family
    )).once

    result = BitvavoAccount::HoldingsProcessor.new(@bitvavo_account).process

    assert_equal false, result[:success]
    assert_equal "holding", result[:failures].first[:kind]
  end

  # An unavailable snapshot is not an empty portfolio. `assets` missing used to
  # read as [], and the absent-holdings sweep then zeroed everything the
  # account held -- silent data loss on a failed fetch.
  test "does not zero holdings when the snapshot carries no assets array" do
    @account.holdings.create!(
      security: @security,
      provider_security: @security,
      qty: 0.5,
      amount: 50_000,
      currency: "EUR",
      date: Date.current - 1.day,
      price: 100_000,
      account_provider_id: @account_provider.id,
      external_id: "bitvavo_BTC_spot_#{Date.current - 1.day}"
    )
    @bitvavo_account.update!(raw_payload: { "status" => "error" })

    result = nil
    assert_no_difference -> { @account.holdings.where(account_provider_id: @account_provider.id).count } do
      result = BitvavoAccount::HoldingsProcessor.new(@bitvavo_account).process
    end

    assert_equal false, result[:success]
    assert_equal 0.5.to_d, @account.holdings.where(account_provider_id: @account_provider.id).order(:date).last.qty
  end

  # Same guard, non-array shape: a payload whose `assets` is a Hash or String
  # is malformed, not empty. A count assertion alone cannot catch the
  # regression, because zeroing rewrites the row rather than removing it --
  # hence the explicit quantity assertion.
  test "does not zero holdings when assets is present but not an array" do
    @account.holdings.create!(
      security: @security,
      provider_security: @security,
      qty: 0.5,
      amount: 50_000,
      currency: "EUR",
      date: Date.current - 1.day,
      price: 100_000,
      account_provider_id: @account_provider.id,
      external_id: "bitvavo_BTC_spot_#{Date.current - 1.day}"
    )
    @bitvavo_account.update!(raw_payload: { "assets" => { "btc" => { "balance" => "0.5" } } })

    result = BitvavoAccount::HoldingsProcessor.new(@bitvavo_account).process

    assert_equal false, result[:success]
    assert_equal 0.5.to_d, @account.holdings.where(account_provider_id: @account_provider.id).order(:date).last.qty
  end

  test "does not import a holding when its non-AUD valuation cannot be converted" do
    @family.update!(currency: "USD")
    @bitvavo_account.update!(raw_payload: {
      "assets" => [
        { "symbol" => "BTC", "balance" => "0.1", "amount_eur" => "1000", "price_eur" => "100000" }
      ]
    })
    BitvavoAccount::SecurityResolver.stubs(:resolve).with("BTC").returns(@security)
    ExchangeRate.stubs(:find_or_fetch_rate).returns(nil)

    result = BitvavoAccount::HoldingsProcessor.new(@bitvavo_account).process

    assert_equal false, result[:success]
    assert_empty @account.holdings.where(account_provider_id: @account_provider.id)
  end
end

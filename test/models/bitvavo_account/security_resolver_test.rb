# frozen_string_literal: true

require "test_helper"

class BitvavoAccount::SecurityResolverTest < ActiveSupport::TestCase
  test "a coin resolves to the shared CRYPTO security priced by the crypto provider" do
    security = BitvavoAccount::SecurityResolver.resolve(" btc ")

    assert_equal "CRYPTO:BTC", security.ticker
    assert_equal Onchain::SecurityResolver::PRICE_PROVIDER, security.price_provider
    assert_equal security, BitvavoAccount::SecurityResolver.resolve("BTC")
  end

  test "fiat and blanks are not holdings" do
    assert_nil BitvavoAccount::SecurityResolver.resolve("EUR")
    assert_nil BitvavoAccount::SecurityResolver.resolve(" ")
  end
end

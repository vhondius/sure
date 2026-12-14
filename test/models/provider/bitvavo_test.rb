# frozen_string_literal: true

require "test_helper"

class Provider::BitvavoTest < ActiveSupport::TestCase
  setup do
    @provider = Provider::Bitvavo.new(api_key: "key", api_secret: "bitvavo")
    @provider.stubs(:sleep)
  end

  test "signs exactly as Bitvavo's documented example" do
    body = '{"market":"BTC-EUR","side":"buy","price":"5000","amount":"1.23","orderType":"limit"}'

    assert_equal "44d022723a20973a18f7ee97398b9fdd405d2d019c8d39e24b8cc0dcb39ca016",
      Provider::Bitvavo.signature(secret: "bitvavo", timestamp: 1548172481125, method: "POST", path: "/v2/order", body: body)
  end

  test "signs the path with its query string and sends the auth headers" do
    travel_to Time.at(1_700_000_000) do
      expected = Provider::Bitvavo.signature(secret: "bitvavo", timestamp: 1_700_000_000_000, method: "GET", path: "/v2/account/history?maxItems=100&page=2")

      stub_request(:get, "https://api.bitvavo.com/v2/account/history?maxItems=100&page=2")
        .with(headers: { "Bitvavo-Access-Key" => "key", "Bitvavo-Access-Timestamp" => "1700000000000", "Bitvavo-Access-Signature" => expected })
        .to_return(status: 200, body: { items: [], currentPage: 2, totalPages: 2 }.to_json, headers: { "Content-Type" => "application/json" })

      assert_equal 2, @provider.get_account_history(page: 2)["currentPage"]
    end
  end

  test "a missing View permission is a permission error" do
    stub_request(:get, "https://api.bitvavo.com/v2/balance")
      .to_return(status: 403, body: { errorCode: 311, error: "No View access" }.to_json, headers: { "Content-Type" => "application/json" })

    assert_raises(Provider::Bitvavo::PermissionError) { @provider.get_balances }
  end

  test "a bad signature is an authentication error and a throttle a rate limit" do
    stub_request(:get, "https://api.bitvavo.com/v2/balance")
      .to_return({ status: 403, body: { errorCode: 309, error: "Invalid signature" }.to_json, headers: { "Content-Type" => "application/json" } },
                 { status: 429, body: { errorCode: 105, error: "Rate limit" }.to_json, headers: { "Content-Type" => "application/json" } })

    assert_raises(Provider::Bitvavo::AuthenticationError) { @provider.get_balances }
    assert_raises(Provider::Bitvavo::RateLimitError) { @provider.get_balances }
  end
end

# frozen_string_literal: true

# Client for Bitvavo's REST API (https://docs.bitvavo.com). Read-only use:
# balances, account history and public prices. A key needs only the
# "Read-only" (View) permission.
class Provider::Bitvavo
  include HTTParty
  include Provider::RateLimitable
  extend SslConfigurable

  class Error < StandardError; end
  class AuthenticationError < Error; end
  class PermissionError < Error; end
  class RateLimitError < Error; end
  class ApiError < Error; end

  BASE_URL = "https://api.bitvavo.com"
  API_PREFIX = "/v2"
  # Bitvavo meters 1000 weight points a minute per key; /balance costs 5 and
  # each history page 1, so this pacing stays far below it.
  MIN_REQUEST_INTERVAL = 0.2
  ACCESS_WINDOW_MS = 10_000
  HISTORY_PAGE_SIZE = 100

  # errorCode values that mean the key itself is wrong or inactive, and the
  # ones that mean it lacks a permission.
  AUTH_ERROR_CODES = [ 300, 301, 302, 304, 305, 306, 307, 308, 309, 313 ].freeze
  PERMISSION_ERROR_CODES = [ 310, 311, 312, 317, 318, 320 ].freeze

  base_uri BASE_URL
  default_options.merge!({ timeout: 30 }.merge(httparty_ssl_options))

  attr_reader :api_key, :api_secret

  def initialize(api_key:, api_secret:)
    @api_key = api_key # pipelock:ignore user-supplied Bitvavo credential kept in memory for signed requests
    @api_secret = api_secret # pipelock:ignore user-supplied Bitvavo credential kept in memory for signed requests
  end

  # @return [Array<Hash>] { "symbol", "available", "inOrder" } for every asset above zero
  def get_balances
    private_get("/balance")
  end

  # One page of the account's transaction history.
  # @return [Hash] { "items" => [...], "currentPage", "totalPages", "maxItems" }
  def get_account_history(page: 1, from_date: nil, max_items: HISTORY_PAGE_SIZE)
    params = { "page" => page, "maxItems" => max_items }
    params["fromDate"] = (from_date.to_time.to_f * 1000).to_i if from_date.present?

    private_get("/account/history", params)
  end

  # Latest trade price of every market, public.
  # @return [Array<Hash>] { "market" => "BTC-EUR", "price" => "..." }
  def get_ticker_prices
    public_get("/ticker/price")
  end

  # The signature over timestamp + method + path (with /v2 and query) + body,
  # HMAC-SHA256 with the secret, hex encoded.
  def self.signature(secret:, timestamp:, method:, path:, body: "")
    OpenSSL::HMAC.hexdigest("sha256", secret, "#{timestamp}#{method}#{path}#{body}")
  end

  private
    def private_get(path, params = {})
      throttle_request
      query = params.any? ? "?#{URI.encode_www_form(params.sort)}" : ""
      signed_path = "#{API_PREFIX}#{path}#{query}"
      timestamp = (Time.now.to_f * 1000).to_i

      response = self.class.get(signed_path, headers: {
        "Bitvavo-Access-Key" => api_key,
        "Bitvavo-Access-Timestamp" => timestamp.to_s,
        "Bitvavo-Access-Signature" => self.class.signature(secret: api_secret, timestamp: timestamp, method: "GET", path: signed_path),
        "Bitvavo-Access-Window" => ACCESS_WINDOW_MS.to_s
      })

      handle_response(response)
    end

    def public_get(path)
      throttle_request
      handle_response(self.class.get("#{API_PREFIX}#{path}"))
    end

    def handle_response(response)
      parsed = response.parsed_response

      if response.code.between?(200, 299)
        raise ApiError, "Malformed Bitvavo API response" unless parsed.is_a?(Array) || parsed.is_a?(Hash)

        return parsed
      end

      code = parsed.is_a?(Hash) ? parsed["errorCode"].to_i : nil
      message = (parsed["error"].presence if parsed.is_a?(Hash)) || "Bitvavo API request failed: #{response.code}"

      raise RateLimitError, message if response.code == 429 || code == 105
      raise PermissionError, message if PERMISSION_ERROR_CODES.include?(code)
      raise AuthenticationError, message if AUTH_ERROR_CODES.include?(code) || response.code == 401
      raise PermissionError, message if response.code == 403

      raise ApiError, message
    end
end

# frozen_string_literal: true

# Keyless XRP Ledger data source backed by a public rippled JSON-RPC node.
# Self-hosters can point it at their own node with XRPL_RPC_URL.
class Provider::XrplRpc
  include HTTParty
  include Provider::HttpTransport
  include Provider::RateLimitable
  extend SslConfigurable

  class Error < StandardError; end
  class InvalidAddressError < Error; end
  class RateLimitError < Error; end
  class ApiError < Error; end

  DEFAULT_BASE_URL = "https://xrplcluster.com/"
  MIN_REQUEST_INTERVAL = 0.25
  MAX_RETRIES = 3
  RETRY_BASE_DELAY = 0.5

  default_options.merge!({ timeout: 30 }.merge(httparty_ssl_options))

  def self.base_url
    ENV["XRPL_RPC_URL"].presence || DEFAULT_BASE_URL
  end

  attr_reader :base_url

  def initialize(base_url: self.class.base_url)
    @base_url = base_url
  end

  # @return [String, nil] the account's balance in drops from the last validated
  #   ledger, or nil when the account has never been funded
  def balance_drops(address)
    result = rpc("account_info", account: address, ledger_index: "validated")
    return nil if result["error"] == "actNotFound"

    drops = result.dig("account_data", "Balance")
    raise ApiError, "XRPL node returned no balance" unless drops.is_a?(String) && drops.match?(/\A\d+\z/)

    drops
  end

  private
    def rpc(method, **params)
      attempts = 0

      begin
        attempts += 1
        throttle_request
        result = translate_transport_errors do
          handle_response(self.class.post(base_url, body: { method: method, params: [ params ] }.to_json, headers: { "Content-Type" => "application/json" }))
        end
        check_result(result)
      rescue RateLimitError => e
        raise if attempts > MAX_RETRIES

        Rails.logger.warn("Provider::XrplRpc - rate limited (attempt #{attempts}/#{MAX_RETRIES}): #{e.message}")
        sleep(RETRY_BASE_DELAY * (2**(attempts - 1)))
        retry
      end
    end

    # rippled answers errors with HTTP 200 and an error code in the result.
    def check_result(result)
      case result["error"]
      when nil, "actNotFound" then result
      when "actMalformed" then raise InvalidAddressError, "XRPL node rejected the address"
      when "slowDown", "tooBusy" then raise RateLimitError, "XRPL node rate limit exceeded"
      else raise ApiError, "XRPL node error: #{result["error"]}"
      end
    end

    def handle_response(response)
      case response.code
      when 200..299
        result = response.parsed_response.is_a?(Hash) ? response.parsed_response["result"] : nil
        raise ApiError, "XRPL node returned an unexpected body" unless result.is_a?(Hash)

        result
      when 429, 503
        raise RateLimitError, "XRPL node rate limit exceeded"
      else
        raise ApiError, "XRPL node API error: #{response.code}"
      end
    end
end

# frozen_string_literal: true

module BitvavoAccount::EurConverter
  class ConversionUnavailableError < StandardError; end

  private

    # Converts an EUR amount (all Bitvavo activity is reported in EUR) into
    # the account's target currency using the exchange rate for `date`.
    # Returns [converted_amount, approximate?, rate_date]: approximate? is
    # true when the nearest available rate came from a different date than
    # requested. Raises when a non-EUR amount cannot be converted. Persisting the raw EUR
    # number with a different currency would corrupt the account valuation.
    def convert_from_eur(amount, date:)
      amount = amount.to_d
      target = target_currency.presence || "EUR"
      return [ amount, false, date ] if target == "EUR"

      rate = ExchangeRate.find_or_fetch_rate(from: "EUR", to: target, date: date)
      raise ConversionUnavailableError, "No EUR-#{target} exchange rate for #{date}" unless rate

      # ExchangeRate validates presence but not numericality, so a zero,
      # negative or non-finite rate is storable -- and multiplying by one
      # silently writes a zeroed or sign-flipped valuation rather than failing.
      numeric_rate = rate.rate.to_d
      unless numeric_rate.finite? && numeric_rate.positive?
        raise ConversionUnavailableError, "EUR-#{target} exchange rate for #{date} is not usable: #{rate.rate.inspect}"
      end

      [ amount * numeric_rate, rate.date != date, rate.date ]
    rescue ConversionUnavailableError => e
      capture_conversion_failure(amount, date, target, e)
      raise
    rescue StandardError => e
      capture_conversion_failure(amount, date, target, e)
      raise ConversionUnavailableError, "EUR conversion failed: #{e.message}"
    end

    def capture_conversion_failure(amount, date, target, error)
      DebugLogEntry.capture(
        category: "provider_sync_error",
        level: "error",
        message: "EUR conversion unavailable for #{target}: #{error.message}",
        source: self.class.name,
        provider_key: "bitvavo",
        family: bitvavo_account.bitvavo_item&.family,
        account_provider: bitvavo_account.account_provider,
        metadata: {
          amount: amount.to_s("F"),
          date: date.to_s,
          target_currency: target,
          error_class: error.class.name
        }
      )
    end
end

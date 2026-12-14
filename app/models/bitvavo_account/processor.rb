# frozen_string_literal: true

# Turns a BitvavoAccount's synced snapshot into the linked Sure account:
# balance, holdings (from balances), and activity (from the account history).
#
# Bitvavo reports every transaction with what was sent and what was received.
# A trade is the transaction whose one side is EUR; its other side is the
# coin. Deposits, withdrawals and rewards in a coin carry no EUR value, so
# they are valued at that day's price of the coin when one is known.
#
# ponytail: coin-to-coin conversions, margin and loan rows are not imported
# as activity (one warning per sync lists them). Holdings stay right because
# they come from the balance snapshot, not from this history.
class BitvavoAccount::Processor
  include BitvavoAccount::EurConverter

  class UnparseableTimestampError < StandardError; end

  TRADE_TYPES = %w[buy sell convert_buy convert_sell].freeze
  MOVEMENT_TYPES = %w[deposit withdrawal].freeze
  REWARD_TYPES = %w[staking fixed_staking affiliate distribution rebate].freeze
  SAFE_RECORD_KEYS = %w[transactionId type sentCurrency receivedCurrency feesCurrency].freeze

  attr_reader :bitvavo_account

  def initialize(bitvavo_account)
    @bitvavo_account = bitvavo_account
  end

  def process
    return unless bitvavo_account.current_account.present?

    holdings_result = BitvavoAccount::HoldingsProcessor.new(bitvavo_account).process
    failures = Array(holdings_result&.dig(:failures))
    process_account!

    skipped = Hash.new(0)
    history.each do |item|
      type = item["type"].to_s
      failure =
        if TRADE_TYPES.include?(type) && !eur_trade?(item)
          skipped["#{type} (coin to coin)"] += 1
          nil
        elsif TRADE_TYPES.include?(type) then process_trade(item)
        elsif MOVEMENT_TYPES.include?(type) then process_movement(item)
        elsif REWARD_TYPES.include?(type) then process_reward(item)
        else
          skipped[type] += 1
          nil
        end
      failures << failure if failure
    end
    log_skipped(skipped) if skipped.any?

    account.ensure_opening_anchor_precedes_entries

    { success: failures.empty?, failures: failures }
  end

  private
    def target_currency
      bitvavo_account.bitvavo_item&.family&.currency
    end

    def account
      bitvavo_account.current_account
    end

    def import_adapter
      @import_adapter ||= Account::ProviderImportAdapter.new(account)
    end

    def history
      Array((bitvavo_account.raw_transactions_payload || {})["history"])
    end

    def process_account!
      amount, stale, rate_date = convert_from_eur((bitvavo_account.current_balance || 0).to_d, date: Date.current)

      account.update!(balance: amount, cash_balance: 0, currency: target_currency)
      bitvavo_account.update!(extra: bitvavo_account.extra.to_h.deep_merge(build_stale_extra(stale, rate_date)))
    end

    # A buy receives the coin and sends EUR; a sell the other way round.
    def process_trade(item)
      sent, received = item["sentCurrency"].to_s.upcase, item["receivedCurrency"].to_s.upcase
      buy = sent == "EUR"
      symbol = buy ? received : sent
      quantity = (buy ? item["receivedAmount"] : item["sentAmount"]).to_d.abs
      eur = (buy ? item["sentAmount"] : item["receivedAmount"]).to_d.abs
      return if quantity.zero?

      security = BitvavoAccount::SecurityResolver.resolve(symbol)
      return unless security

      date = parse_date!(item)
      amount, = convert_from_eur(buy ? eur : -eur, date: date)

      Entry.transaction do
        import_adapter.import_trade(
          external_id: "bitvavo_#{item["transactionId"]}",
          security: security,
          quantity: buy ? quantity : -quantity,
          price: amount.abs / quantity,
          amount: amount,
          currency: target_currency,
          date: date,
          name: "#{buy ? "Buy" : "Sell"} #{quantity.round(8)} #{symbol}",
          source: "bitvavo",
          activity_label: buy ? "Buy" : "Sell"
        )

        import_fee(item, symbol: symbol, unit_eur: eur / quantity, date: date)
      end
      nil
    rescue StandardError => e
      log_record_failure(item, e)
    end

    def eur_trade?(item)
      [ item["sentCurrency"], item["receivedCurrency"] ].map { |currency| currency.to_s.upcase }.count("EUR") == 1
    end

    # EUR in or out is a contribution or withdrawal; a coin in or out the same,
    # valued at that day's price.
    def process_movement(item)
      deposit = item["type"] == "deposit"
      symbol = (deposit ? item["receivedCurrency"] : item["sentCurrency"]).to_s.upcase
      quantity = (deposit ? item["receivedAmount"] : item["sentAmount"]).to_d.abs
      date = parse_date!(item)
      value = value_in_target(symbol, quantity, date)
      label = deposit ? "Contribution" : "Withdrawal"

      Entry.transaction do
        import_adapter.import_transaction(
          external_id: "bitvavo_#{item["transactionId"]}",
          amount: deposit ? -value : value,
          currency: target_currency,
          date: date,
          name: symbol == "EUR" ? "Bitvavo #{label.downcase}" : "#{label} #{quantity.round(8)} #{symbol}",
          source: "bitvavo",
          investment_activity_label: label,
          extra: { "bitvavo" => item.slice(*SAFE_RECORD_KEYS) }
        )

        import_fee(item, symbol: symbol, unit_eur: nil, date: date)
      end
      nil
    rescue StandardError => e
      log_record_failure(item, e)
    end

    def process_reward(item)
      symbol = item["receivedCurrency"].to_s.upcase
      quantity = item["receivedAmount"].to_d.abs
      return if quantity.zero?

      date = parse_date!(item)
      value = value_in_target(symbol, quantity, date)

      import_adapter.import_transaction(
        external_id: "bitvavo_#{item["transactionId"]}",
        amount: -value,
        currency: target_currency,
        date: date,
        name: "#{item["type"].to_s.humanize} #{quantity.round(8)} #{symbol}",
        source: "bitvavo",
        investment_activity_label: item["type"].to_s.include?("staking") ? "Interest" : "Other",
        extra: { "bitvavo" => item.slice(*SAFE_RECORD_KEYS) }
      )
      nil
    rescue StandardError => e
      log_record_failure(item, e)
    end

    # Fees come in EUR or in the traded coin. A coin fee is valued at the
    # trade's own unit price when there is one, else at that day's price.
    def import_fee(item, symbol:, unit_eur:, date:)
      fee = item["feesAmount"].to_d.abs
      return unless fee.positive?

      fee_currency = item["feesCurrency"].to_s.upcase
      value =
        if fee_currency == "EUR" then convert_from_eur(fee, date: date).first
        elsif fee_currency == symbol && unit_eur then convert_from_eur(fee * unit_eur, date: date).first
        else value_in_target(fee_currency, fee, date)
        end
      return unless value.positive?

      import_adapter.import_transaction(
        external_id: "bitvavo_fee_#{item["transactionId"]}",
        amount: value,
        currency: target_currency,
        date: date,
        name: "Bitvavo fee #{symbol}",
        source: "bitvavo",
        investment_activity_label: "Fee",
        extra: { "bitvavo" => item.slice(*SAFE_RECORD_KEYS) }
      )
    end

    # The value of a quantity of EUR or of a coin, in the family currency.
    # Zero when no price for that day is known: the movement is still recorded.
    def value_in_target(symbol, quantity, date)
      return convert_from_eur(quantity, date: date).first if symbol == "EUR"

      price = BitvavoAccount::SecurityResolver.resolve(symbol)&.find_or_fetch_price(date: date)
      return 0.to_d unless price

      Money.new(quantity * price.price, price.currency).exchange_to(target_currency).amount
    rescue StandardError => e
      Rails.logger.warn("BitvavoAccount::Processor - no #{symbol} price for #{date}: #{e.class}")
      0.to_d
    end

    def parse_date!(item)
      Time.zone.parse(item["executedAt"].to_s)&.to_date ||
        raise(UnparseableTimestampError, "Bitvavo transaction has unparseable executedAt #{item["executedAt"].inspect}")
    rescue ArgumentError
      raise UnparseableTimestampError, "Bitvavo transaction has unparseable executedAt #{item["executedAt"].inspect}"
    end

    def log_skipped(counts)
      DebugLogEntry.capture(
        category: "provider_sync_error",
        level: "info",
        message: "Bitvavo history rows not imported as activity: #{counts.map { |type, count| "#{type} x#{count}" }.join(", ")}",
        source: self.class.name,
        provider_key: "bitvavo",
        family: bitvavo_account.bitvavo_item&.family,
        account_provider: bitvavo_account.account_provider,
        metadata: { skipped: counts }
      )
    end

    def log_record_failure(item, error)
      details = item.is_a?(Hash) ? item.slice(*SAFE_RECORD_KEYS) : {}

      DebugLogEntry.capture(
        category: "provider_sync_error",
        level: "error",
        message: "Failed to process Bitvavo #{details["type"]} record: #{error.message}",
        source: self.class.name,
        provider_key: "bitvavo",
        family: bitvavo_account.bitvavo_item&.family,
        account_provider: bitvavo_account.account_provider,
        metadata: { record: details, error_class: error.class.name }
      )
      { kind: details["type"], error: error.message, error_class: error.class.name, record: details }
    end

    def build_stale_extra(stale, rate_date)
      { "bitvavo" => { "stale_rate" => stale, "rate_target_date" => Date.current.to_s, "rate_used_date" => rate_date&.to_s } }
    end
end

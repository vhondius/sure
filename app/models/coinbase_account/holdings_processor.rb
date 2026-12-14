# Turns the combined Coinbase account's asset snapshot into Holdings: one per
# crypto wallet with a balance. Fiat wallets are the account's cash, not
# holdings. A holding no longer in the snapshot is zeroed.
class CoinbaseAccount::HoldingsProcessor
  def initialize(coinbase_account)
    @coinbase_account = coinbase_account
  end

  def process
    return unless account&.accountable_type == "Crypto"

    assets = coinbase_account.raw_payload&.dig("assets")
    # No assets array means an unknown snapshot, not an empty portfolio:
    # zeroing every holding from it would be wrong.
    return unless assets.is_a?(Array)

    held = assets.reject { |asset| asset["fiat"] }
    present_ids = held.filter_map { |asset| import_asset(asset)&.security_id }
    zero_absent_holdings(present_ids)
  end

  private

    attr_reader :coinbase_account

    def account
      coinbase_account.current_account
    end

    def currency
      coinbase_account.raw_payload&.dig("native_balance", "currency") || account.currency
    end

    def import_asset(asset)
      security = resolve_security(asset["symbol"], asset["name"])
      return unless security

      import_adapter.import_holding(
        security: security,
        quantity: asset["balance"].to_d,
        amount: asset["amount"].to_d,
        currency: currency,
        date: Date.current,
        price: asset["price"]&.to_d || 0,
        cost_basis: nil,
        external_id: "coinbase_#{asset["symbol"]}_#{Date.current}",
        account_provider_id: coinbase_account.account_provider&.id,
        source: "coinbase",
        delete_future_holdings: false
      )
    rescue => e
      Rails.logger.error("CoinbaseAccount::HoldingsProcessor - #{asset["symbol"]}: #{e.message}")
      DebugLogEntry.capture(
        category: "provider_sync_error",
        level: "error",
        message: "Failed to process Coinbase holding #{asset["symbol"]}: #{e.message}",
        source: self.class.name,
        provider_key: "coinbase",
        family: coinbase_account.coinbase_item.family,
        account_provider: coinbase_account.account_provider,
        metadata: { symbol: asset["symbol"], error_class: e.class.name }
      )
      nil
    end

    def zero_absent_holdings(present_ids)
      link = coinbase_account.account_provider
      return unless link

      account.holdings
        .where(account_provider_id: link.id)
        .where.not(security_id: present_ids)
        .includes(:security)
        .to_a
        .uniq(&:security_id)
        .each do |holding|
          import_adapter.import_holding(
            security: holding.security,
            quantity: 0,
            amount: 0,
            currency: currency,
            date: Date.current,
            price: 0,
            cost_basis: nil,
            external_id: "coinbase_absent_#{holding.security_id}_#{Date.current}",
            account_provider_id: link.id,
            source: "coinbase",
            delete_future_holdings: false
          )
        end
    end

    # The shared CRYPTO:<SYMBOL> security, priced like on-chain wallets and
    # Bitvavo, so one coin held in several places has one price history.
    def resolve_security(symbol, name)
      Onchain::SecurityResolver.resolve(symbol: symbol, name: name, canonicalize: false)
    end

    def import_adapter
      @import_adapter ||= Account::ProviderImportAdapter.new(account)
    end
end

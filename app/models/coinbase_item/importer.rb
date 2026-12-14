# Imports wallet/account data from Coinbase API.
# Fetches accounts, balances, and transaction history.
class CoinbaseItem::Importer
  COMBINED_ACCOUNT_ID = "combined"

  attr_reader :coinbase_item, :coinbase_provider

  # @param coinbase_item [CoinbaseItem] Item containing accounts to import
  # @param coinbase_provider [Provider::Coinbase] API client instance
  def initialize(coinbase_item, coinbase_provider:)
    @coinbase_item = coinbase_item
    @coinbase_provider = coinbase_provider
  end

  # Imports every Coinbase wallet into the connection's single combined
  # CoinbaseAccount: one holding per crypto wallet, fiat wallets as cash, and
  # the transaction history of all crypto wallets together.
  # @return [Hash] Result with :success, :wallets_imported
  def import
    Rails.logger.info "CoinbaseItem::Importer - Starting import for item #{coinbase_item.id}"

    wallets = Array(fetch_accounts)
    coinbase_item.upsert_coinbase_snapshot!(wallets)
    @native_currency = wallets.filter_map { |wallet| wallet.dig("native_balance", "currency") }.first ||
                       coinbase_item.family.currency

    coinbase_account = coinbase_item.coinbase_accounts.find_or_initialize_by(account_id: COMBINED_ACCOUNT_ID)
    assets = wallets.filter_map { |wallet| parse_asset(wallet) }
    fetched, truncated = fetch_all_transactions(coinbase_account, wallets)
    upsert_combined_account(coinbase_account, wallets, assets, fetched, truncated)
    remove_per_wallet_accounts

    { success: true, wallets_imported: wallets.size }
  end

  private

    # A partial wallet list is never taken as the whole list: wallets missing
    # from it would look like they don't exist. Record why and fail the sync.
    def fetch_accounts
      coinbase_provider.get_accounts
    rescue Provider::Coinbase::PartialResultError => e
      DebugLogEntry.capture(
        category: "provider_sync_error",
        level: "warn",
        message: "Incomplete Coinbase wallet list (#{e.partial_results.size} fetched): #{e.message}",
        source: self.class.name,
        provider_key: "coinbase",
        family: coinbase_item.family,
        metadata: { coinbase_item_id: coinbase_item.id }
      )
      raise
    end

    # Coinbase's own native currency when it reports one, else the family's.
    attr_reader :native_currency

    # { symbol, name, balance, fiat, amount, price } for one wallet with a
    # balance. amount and price are in the native currency, nil when no price
    # is known (that wallet is then left out of the value, not guessed).
    def parse_asset(wallet)
      symbol = (wallet.dig("balance", "currency") || wallet.dig("currency", "code")).to_s.upcase
      balance = wallet.dig("balance", "amount").to_d
      return if symbol.blank? || balance.zero?

      fiat = wallet.dig("currency", "type") == "fiat"
      amount = wallet.dig("native_balance", "amount")&.to_d
      amount ||= balance if symbol == native_currency
      if amount.nil?
        price = coinbase_provider.get_spot_price("#{symbol}-#{native_currency}")&.dig("amount")&.to_d
        amount = (balance * price).round(2) if price&.positive?
      end

      {
        "symbol" => symbol,
        "name" => wallet.dig("currency", "name"),
        "balance" => balance.to_s("F"),
        "fiat" => fiat,
        "amount" => amount&.to_s("F"),
        "price" => amount && (amount / balance).round(8).to_s("F")
      }
    end

    # Every crypto wallet's history, merged into the stored history by id so
    # a wallet whose fetch failed or was cut short keeps what was stored.
    # Fiat wallets are skipped: their cash movements are not trades.
    def fetch_all_transactions(coinbase_account, wallets)
      by_id = (coinbase_account.raw_transactions_payload&.dig("transactions") || []).index_by { |txn| txn["id"] }
      truncated = false

      wallets.each do |wallet|
        next if wallet.dig("currency", "type") == "fiat"

        begin
          coinbase_provider.get_transactions(wallet["id"]).each { |txn| by_id[txn["id"]] = txn }
        rescue Provider::Coinbase::PartialResultError => e
          e.partial_results.each { |txn| by_id[txn["id"]] = txn }
          truncated = true
          record_transactions_incident(coinbase_account, e, wallet["id"], partial: true)
        rescue Provider::Coinbase::ApiError, Provider::Coinbase::RateLimitError => e
          # RateLimitError is a sibling of ApiError, not a subclass.
          truncated = true
          record_transactions_incident(coinbase_account, e, wallet["id"])
        end
      end

      [ by_id.values, truncated ]
    end

    def upsert_combined_account(coinbase_account, wallets, assets, transactions, truncated)
      currency = native_currency
      total = assets.sum(0.to_d) { |asset| asset["amount"].to_d }.round(2)

      coinbase_account.assign_attributes(
        name: coinbase_item.name.presence || "Coinbase",
        currency: currency,
        current_balance: total,
        account_type: COMBINED_ACCOUNT_ID,
        account_status: "active",
        provider: "coinbase",
        raw_payload: {
          "wallets" => wallets,
          "assets" => assets,
          "native_balance" => { "amount" => total.to_s("F"), "currency" => currency },
          "fetched_at" => Time.current.iso8601
        },
        raw_transactions_payload: {
          "transactions" => transactions,
          "fetched_at" => Time.current.iso8601,
          "truncated" => truncated
        },
        institution_metadata: {
          "name" => "Coinbase",
          "domain" => "coinbase.com",
          "assets" => assets.map { |asset| asset["symbol"] }
        }
      )
      coinbase_account.save!

      Rails.logger.info(
        "CoinbaseItem::Importer - #{assets.size} assets, #{transactions.size} transactions#{" (truncated)" if truncated}"
      )
    end

    # Connections made before wallets were combined have one CoinbaseAccount
    # per wallet. Dropping them unlinks those Sure accounts, which keep their
    # history as manual accounts; the combined account replaces them.
    def remove_per_wallet_accounts
      coinbase_item.coinbase_accounts.where.not(account_id: COMBINED_ACCOUNT_ID).find_each(&:destroy!)
    end

    def record_transactions_incident(coinbase_account, error, account_id, partial: false)
      DebugLogEntry.capture(
        category: "provider_sync_error",
        level: "warn",
        message: "#{partial ? "Partial" : "No"} transactions fetched this sync (#{error.class.name.demodulize}) for account #{account_id}: #{error.message}",
        source: self.class.name,
        provider_key: "coinbase",
        family: coinbase_item.family,
        account_provider: coinbase_account.account_provider,
        metadata: { coinbase_item_id: coinbase_item.id, account_id: account_id }
      )
    end
end

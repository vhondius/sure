# frozen_string_literal: true

class BitvavoItem::Importer
  # 100 items a page; this is 50,000 transactions.
  # ponytail: the whole history is read on every sync. Fine for a personal
  # account; page from the last seen transaction if that ever gets slow.
  MAX_HISTORY_PAGES = 500

  class HistoryTruncatedError < StandardError; end

  attr_reader :bitvavo_item, :bitvavo_provider

  def initialize(bitvavo_item, bitvavo_provider:)
    @bitvavo_item = bitvavo_item
    @bitvavo_provider = bitvavo_provider
  end

  # Fetches balances, EUR prices and the account history, and stores them on
  # the connection's single combined BitvavoAccount. Marks the item as needing
  # new credentials on a permission failure; other errors propagate.
  def import
    balances = Array(bitvavo_provider.get_balances)
    prices = eur_prices
    history = fetch_history

    assets = parse_assets(balances, prices)
    total_eur = assets.sum { |asset| asset[:amount_eur].to_d }.round(2)
    bitvavo_account = upsert_bitvavo_account(assets: assets, balances: balances, history: history, total_eur: total_eur)

    bitvavo_item.upsert_bitvavo_snapshot!({ "balances" => balances, "imported_at" => Time.current.iso8601 })

    { success: true, account_id: bitvavo_account.id, assets_imported: assets.size, transactions_imported: history.size, total_eur: total_eur }
  rescue Provider::Bitvavo::PermissionError => e
    bitvavo_item.update!(status: :requires_update)
    raise e
  end

  private
    # { "BTC" => 45000.12, ... } from every *-EUR market.
    def eur_prices
      Array(bitvavo_provider.get_ticker_prices).each_with_object({}) do |ticker, prices|
        base, quote = ticker["market"].to_s.split("-", 2)
        raw = ticker["price"].to_s
        next unless quote == "EUR" && raw.match?(/\A\d+(\.\d+)?\z/)

        prices[base] = raw.to_d if raw.to_d.positive?
      end
    end

    def fetch_history
      items_by_id = {}
      page = 1

      loop do
        result = bitvavo_provider.get_account_history(page: page, from_date: bitvavo_item.sync_start_date)
        Array(result["items"]).each { |item| items_by_id[item["transactionId"]] = item }

        total_pages = result["totalPages"].to_i
        break if page >= total_pages

        if page >= MAX_HISTORY_PAGES
          # Saving part of the history would read as the whole of it.
          raise HistoryTruncatedError, "Bitvavo history has more than #{MAX_HISTORY_PAGES} pages"
        end

        page += 1
      end

      items_by_id.values
    end

    # Balance held = available + reserved for open orders. An asset without a
    # EUR market is stored without a value and reported, not guessed.
    def parse_assets(balances, prices)
      missing = []

      assets = balances.filter_map do |entry|
        symbol = entry["symbol"].to_s.upcase
        balance = entry["available"].to_d + entry["inOrder"].to_d
        next if symbol.blank? || balance.zero?

        price = symbol == "EUR" ? 1.to_d : prices[symbol]
        missing << symbol if price.nil?

        {
          symbol: symbol,
          balance: balance.to_s("F"),
          amount_eur: price && (balance * price).round(2).to_s("F"),
          price_eur: price&.to_s("F"),
          source: "spot"
        }
      end

      log_missing_prices(missing) if missing.any?
      assets
    end

    def log_missing_prices(symbols)
      DebugLogEntry.capture(
        category: "provider_sync_error",
        level: "warn",
        message: "Bitvavo has no EUR price for #{symbols.join(", ")}; left out of the balance",
        source: self.class.name,
        provider_key: "bitvavo",
        family: bitvavo_item.family,
        metadata: { bitvavo_item_id: bitvavo_item.id, symbols: symbols }
      )
    end

    def upsert_bitvavo_account(assets:, balances:, history:, total_eur:)
      bitvavo_item.bitvavo_accounts.find_or_initialize_by(account_id: "combined").tap do |account|
        account.assign_attributes(
          name: bitvavo_item.institution_name.presence || "Bitvavo",
          account_type: "combined",
          currency: "EUR",
          current_balance: total_eur,
          institution_metadata: institution_metadata(assets),
          raw_payload: {
            "balances" => balances,
            "assets" => assets.map(&:stringify_keys),
            "fetched_at" => Time.current.iso8601
          },
          raw_transactions_payload: {
            "history" => history,
            "fetched_at" => Time.current.iso8601
          },
          extra: account.extra.to_h.deep_merge(price_metadata(assets))
        )
        account.save!
      end
    end

    def institution_metadata(assets)
      {
        "name" => "Bitvavo",
        "domain" => "bitvavo.com",
        "url" => "https://bitvavo.com",
        "color" => "#0051FF",
        "asset_count" => assets.size,
        "assets" => assets.map { |asset| asset[:symbol] }
      }
    end

    def price_metadata(assets)
      { "bitvavo" => { "missing_prices" => assets.select { |asset| asset[:price_eur].nil? }.map { |asset| asset[:symbol] } } }
    end
end

# frozen_string_literal: true

# Resolves a Bitvavo asset to the shared CRYPTO:<SYMBOL> security, bound to the
# crypto price provider exactly as on-chain wallets do, so a coin held on
# Bitvavo and in a wallet is one security with one price history.
class BitvavoAccount::SecurityResolver
  class << self
    # @return [Security, nil] nil for fiat and blank symbols, which are not holdings
    def resolve(symbol)
      normalized = normalize_symbol(symbol)
      return nil if normalized.blank? || BitvavoAccount::FIAT_CURRENCIES.include?(normalized)

      Onchain::SecurityResolver.resolve(symbol: normalized, canonicalize: false)
    end

    def normalize_symbol(symbol)
      symbol.to_s.strip.upcase.presence
    end
  end
end

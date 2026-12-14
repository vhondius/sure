# frozen_string_literal: true

# The XRP Ledger's native coin, read from a classic r-address.
#
# ponytail: balance only. No account_tx history and no trust-line (issued)
# tokens; add them when someone holds tokens on the ledger. The balance
# includes the account reserve, which the owner holds but cannot spend.
class Onchain::XrplAdapter
  include Onchain::ChainAdapter

  ALPHABET = "rpshnaf39wBUDNEGHJKLM4PQRST7VWXYZ2bcdeCg65jkm8oFqi1tuvAxyz"
  DROPS_PER_XRP = 1_000_000.to_d

  def initialize(credentials: {})
    @credentials = credentials
  end

  # A version-0 account ID: 0x00 followed by 20 bytes, checksum verified.
  def valid_address?(address)
    text = address.to_s.strip
    return false unless text.match?(/\Ar[#{ALPHABET}]{24,34}\z/o)

    payload = Onchain::BitcoinPublicKey.base58check_decode(text, alphabet: ALPHABET)
    payload&.bytesize == 21 && payload.getbyte(0).zero?
  rescue ArgumentError
    false
  end

  def fetch_snapshot(address)
    raise Onchain::Chains::Error, "Invalid XRP Ledger address" unless valid_address?(address)

    wrap_provider_errors do
      # nil: the account was never funded, which on this ledger means empty.
      drops = provider.balance_drops(address.to_s.strip) || "0"

      Onchain::Snapshot.new(
        assets: [ definition.native_asset(quantity: drops.to_d / DROPS_PER_XRP) ],
        movements: []
      )
    rescue Provider::XrplRpc::InvalidAddressError
      raise Onchain::Chains::Error, "Invalid XRP Ledger address"
    end
  end

  def provider_error_classes
    [ Provider::XrplRpc::RateLimitError, Provider::XrplRpc::Error ]
  end

  private
    def definition
      Onchain::Chains.find!(Onchain::Chains::XRP)
    end

    def provider
      @provider ||= Provider::XrplRpc.new
    end
end

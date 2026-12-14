# frozen_string_literal: true

# On-chain networks the operator adds without a code change: any EVM network
# with a Blockscout explorer, and any Cosmos SDK chain with a public REST node.
# Both families already read every network through one adapter, so a network
# is only data. Other chains each need an adapter of their own.
#
# Stored instance-wide in Setting.custom_onchain_chains as JSON.
class Onchain::CustomChains
  FAMILIES = %w[evm cosmos].freeze
  KEY_PATTERN = /\A[a-z][a-z0-9_]{1,30}\z/
  PREFIX_PATTERN = /\A[a-z]{1,20}\z/
  DENOM_PATTERN = /\A[a-z][a-z0-9\/]{1,127}\z/
  # Blockscout's zero address always has activity, so a working explorer says yes.
  EVM_PROBE_ADDRESS = "0x0000000000000000000000000000000000000000"

  class Invalid < StandardError; end
  class InUse < StandardError; end

  class << self
    # @return [Array<Hash>] stored entries, symbol keys
    def all
      JSON.parse(Setting.custom_onchain_chains.presence || "[]").map(&:symbolize_keys)
    rescue JSON::ParserError
      []
    end

    # Parsed once per stored value: the registry asks for these on every lookup.
    def definitions
      raw = Setting.custom_onchain_chains.to_s
      return @definitions if @definitions_source == raw

      @definitions_source = raw
      @definitions = all.filter_map { |entry| definition_for(entry) }
    end

    # Validates, checks the endpoint answers, then stores.
    # @raise [Invalid] with a message fit for the user
    def add!(params)
      entry = normalize(params)
      validate!(entry)
      probe!(entry)
      save(all + [ entry ])
      entry
    end

    # @raise [InUse] while a tracked wallet still uses the network
    def remove!(key)
      raise InUse, "#{key} is still used by a tracked wallet" if OnchainWalletAccount.where(chain: key).exists?

      save(all.reject { |entry| entry[:key] == key })
    end

    private
      def definition_for(entry)
        case entry[:family]
        when "evm" then Onchain::Chains.evm_definition(entry.slice(:key, :symbol, :name, :explorer_url))
        when "cosmos" then Onchain::Chains.cosmos_definition(entry.slice(:key, :symbol, :name, :prefix, :denom, :decimals, :rest_url))
        end
      end

      def normalize(params)
        params = params.to_h.symbolize_keys
        symbol = params[:symbol].to_s.strip.upcase
        entry = {
          family: params[:family].to_s,
          key: params[:key].to_s.strip.downcase,
          symbol: symbol,
          name: params[:name].to_s.strip.presence || symbol
        }

        if entry[:family] == "cosmos"
          entry.merge(
            prefix: params[:prefix].to_s.strip.downcase,
            denom: params[:denom].to_s.strip,
            decimals: Integer(params[:decimals].to_s, exception: false),
            rest_url: params[:rest_url].to_s.strip.chomp("/")
          )
        else
          entry.merge(explorer_url: params[:explorer_url].to_s.strip.chomp("/"))
        end
      end

      def validate!(entry)
        invalid!("Choose EVM or Cosmos") unless FAMILIES.include?(entry[:family])
        invalid!("Key must be 2-31 lowercase letters, digits or underscores, starting with a letter") unless KEY_PATTERN.match?(entry[:key])
        invalid!("#{entry[:key]} already exists") if Onchain::Chains.exists?(entry[:key])
        invalid!("Symbol is not a valid ticker") unless Onchain::SecurityResolver::SYMBOL_PATTERN.match?(entry[:symbol])

        if entry[:family] == "cosmos"
          invalid!("Address prefix must be lowercase letters") unless PREFIX_PATTERN.match?(entry[:prefix])
          invalid!("Denom is not valid") unless DENOM_PATTERN.match?(entry[:denom])
          invalid!("Decimals must be between 0 and 18") unless entry[:decimals]&.between?(0, 18)
          validate_url!(entry[:rest_url])
        else
          validate_url!(entry[:explorer_url])
        end
      end

      def validate_url!(url)
        uri = URI.parse(url)
        invalid!("Use an https URL") unless uri.is_a?(URI::HTTPS) && uri.host.present?
      rescue URI::InvalidURIError
        invalid!("Use an https URL")
      end

      def probe!(entry)
        if entry[:family] == "cosmos"
          Provider::CosmosRest.new(base_url: entry[:rest_url]).network
        else
          # A page that is not Blockscout answers "no activity" rather than failing.
          answered = Provider::Blockscout.new(chain: entry[:key], base_url: entry[:explorer_url], max_retries: 0).has_activity?(EVM_PROBE_ADDRESS)
          raise Provider::Blockscout::Error, "no answer for the zero address" unless answered
        end
      rescue StandardError => e
        invalid!("The endpoint did not answer like a #{entry[:family] == "cosmos" ? "Cosmos REST node" : "Blockscout explorer"} (#{e.class.name.demodulize})")
      end

      def save(entries)
        Setting.custom_onchain_chains = entries.to_json
      end

      def invalid!(message)
        raise Invalid, message
      end
  end
end

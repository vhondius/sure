# frozen_string_literal: true

module BitvavoItem::Provided
  extend ActiveSupport::Concern

  # A Provider::Bitvavo client authenticated with this connection's stored
  # credentials, or nil until both are configured.
  def bitvavo_provider
    return nil unless credentials_configured?

    Provider::Bitvavo.new(api_key: api_key.to_s.strip, api_secret: api_secret.to_s.strip)
  end
end

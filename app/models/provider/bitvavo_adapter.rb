# frozen_string_literal: true

class Provider::BitvavoAdapter < Provider::Base
  include Provider::Syncable
  include Provider::InstitutionMetadata

  Provider::Factory.register("BitvavoAccount", self)
  declares_connection key: "bitvavo", name: "Bitvavo", panel: true,
                      metadata: { region: "EU", kinds: %w[Crypto], maturity: :beta, logo_text: "BV", logo_color: "#0051FF", domain: "bitvavo.com" },
                      lists: {
                        settings_page: %i[active ordered],
                        settings_panel: %i[active ordered],
                        accounts_index: ->(items) { items.ordered.with_attached_logo.includes(:bitvavo_accounts, :accounts) }
                      }

  # Bitvavo only supplies read-only exchange balances, so it can only back
  # the combined Crypto account type.
  def self.supported_account_types
    %w[Crypto]
  end

  # One connection card config per active, credentialed Bitvavo connection
  # the family has, for the account-linking UI. A single "connect Bitvavo"
  # card when none exist yet.
  def self.connection_configs(family:)
    return [] unless family.can_connect_bitvavo?

    bitvavo_items = family.bitvavo_items.active.credentials_configured.ordered.select(&:credentials_configured?)
    return [ connection_config_for(nil) ] if bitvavo_items.empty?

    bitvavo_items.map { |bitvavo_item| connection_config_for(bitvavo_item) }
  end

  # Resolves and returns an authenticated Provider::Bitvavo client for the
  # given family/connection, or nil if none is configured.
  def self.build_provider(family: nil, bitvavo_item_id: nil)
    return nil unless family.present?

    bitvavo_item = resolve_bitvavo_item(family, bitvavo_item_id)
    return nil unless bitvavo_item&.credentials_configured?

    bitvavo_item.bitvavo_provider
  end

  def provider_name
    "bitvavo"
  end

  # Path to trigger a manual sync of this account's connection.
  def sync_path
    return unless item

    Rails.application.routes.url_helpers.sync_bitvavo_item_path(item)
  end

  # The BitvavoItem connection backing this account.
  def item
    provider_account.bitvavo_item
  end

  # Bitvavo is read-only, so holdings it no longer reports are zeroed out
  # (see HoldingsProcessor#mark_absent_provider_holdings_zero!) rather than
  # deleted -- the provider adapter never deletes holdings itself.
  def can_delete_holdings?
    false
  end

  def institution_domain
    institution_metadata_value("domain")
  end

  def institution_name
    institution_metadata_value("name")
  end

  def institution_url
    institution_metadata_value("url")
  end

  def institution_color
    institution_metadata_value("color")
  end

  # Connection-card config for one Bitvavo connection (or the "connect new"
  # card when bitvavo_item is nil): display name/description and the paths
  # for linking a new or existing account to it.
  def self.connection_config_for(bitvavo_item)
    path_params = ->(extra = {}) do
      bitvavo_item.present? ? extra.merge(bitvavo_item_id: bitvavo_item.id) : extra
    end

    {
      key: bitvavo_item.present? ? "bitvavo_#{bitvavo_item.id}" : "bitvavo",
      name: bitvavo_item.present? ? I18n.t("bitvavo_items.provider_connection.name", name: bitvavo_item.name) : I18n.t("bitvavo_items.provider_connection.default_name"),
      description: bitvavo_item.present? ? I18n.t("bitvavo_items.provider_connection.description", name: bitvavo_item.name) : I18n.t("bitvavo_items.provider_connection.default_description"),
      can_connect: true,
      new_account_path: ->(accountable_type, return_to) {
        Rails.application.routes.url_helpers.select_accounts_bitvavo_items_path(
          path_params.call(accountable_type: accountable_type, return_to: return_to)
        )
      },
      existing_account_path: ->(account_id) {
        Rails.application.routes.url_helpers.select_existing_account_bitvavo_items_path(
          path_params.call(account_id: account_id)
        )
      }
    }
  end
  private_class_method :connection_config_for

  # The BitvavoItem to act on: the one explicitly given by id, or the
  # family's single credentialed connection when there's exactly one and no
  # id was given. Returns nil when ambiguous (multiple connections, no id)
  # or the resolved item lacks configured credentials.
  def self.resolve_bitvavo_item(family, bitvavo_item_id)
    if bitvavo_item_id.present?
      item = family.bitvavo_items.active.credentials_configured.find_by(id: bitvavo_item_id)
      return item if item&.credentials_configured?

      return nil
    end

    credentialed_items = family.bitvavo_items.active.credentials_configured.ordered.select(&:credentials_configured?)
    return credentialed_items.first if credentialed_items.one?

    nil
  end
  private_class_method :resolve_bitvavo_item

  private

    # Institution metadata field, preferring the value cached on the account
    # (from its last import) and falling back to the live connection.
    def institution_metadata_value(key)
      metadata = provider_account.institution_metadata || {}
      metadata[key] || item&.public_send("institution_#{key}")
    end
end

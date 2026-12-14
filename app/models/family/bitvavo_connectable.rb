# frozen_string_literal: true

module Family::BitvavoConnectable
  extend ActiveSupport::Concern

  included do
    has_many :bitvavo_items, dependent: :destroy
  end

  # Whether this family is allowed to connect a Bitvavo account. Always
  # true today; exists as the hook other connectable concerns use for
  # plan/feature gating.
  def can_connect_bitvavo?
    true
  end

  # Creates a new Bitvavo connection with the given credentials, sets its
  # institution branding, and queues the first sync.
  def create_bitvavo_item!(api_key:, api_secret:, item_name: nil)
    item = bitvavo_items.create!(
      name: item_name.presence || I18n.t("bitvavo_items.create.default_name"),
      api_key: api_key,
      api_secret: api_secret
    )

    item.set_bitvavo_institution_defaults!
    item.sync_later
    item
  end

  # True when this family has at least one active Bitvavo connection with
  # both API credentials configured.
  def has_bitvavo_credentials?
    bitvavo_items.active.any?(&:credentials_configured?)
  end
end

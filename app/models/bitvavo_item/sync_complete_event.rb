# frozen_string_literal: true

class BitvavoItem::SyncCompleteEvent
  # Wraps the BitvavoItem to broadcast a sync-complete update for.
  def initialize(bitvavo_item)
    unless bitvavo_item.respond_to?(:family) && bitvavo_item.respond_to?(:id)
      raise ArgumentError, "bitvavo_item is required"
    end

    @bitvavo_item = bitvavo_item
  end

  # Tells the family's browsers the sync finished, so each re-fetches the page
  # with its own permissions. Logs and swallows failures -- a broadcast issue
  # shouldn't fail the sync itself.
  def broadcast
    # Not the rendered card: it lists every account on the connection and a
    # broadcast has no viewer to filter for (#3630). The toast re-fetches the
    # page per viewer.
    @bitvavo_item.family.broadcast_sync_complete
  rescue StandardError => e
    Rails.logger.warn("BitvavoItem::SyncCompleteEvent failed for #{@bitvavo_item.id}: #{e.class}")
  end
end

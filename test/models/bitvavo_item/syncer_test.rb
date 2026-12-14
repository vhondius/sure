# frozen_string_literal: true

require "test_helper"

class BitvavoItem::SyncerTest < ActiveSupport::TestCase
  setup do
    @family = families(:dylan_family)
    @item = BitvavoItem.create!(family: @family, name: "Bitvavo", api_key: "k", api_secret: "s")
    @bitvavo_account = @item.bitvavo_accounts.create!(
      name: "Bitvavo",
      account_id: "combined",
      account_type: "combined",
      currency: "EUR",
      current_balance: 1000
    )
    @account = Account.create!(
      family: @family,
      name: "Bitvavo",
      balance: 0,
      currency: "EUR",
      accountable: Crypto.create!(subtype: "exchange")
    )
    AccountProvider.create!(account: @account, provider: @bitvavo_account)
  end

  test "raises and captures debug log when linked account processing fails" do
    sync = @item.syncs.create!
    @item.expects(:import_latest_bitvavo_data).returns(success: true)
    @item.expects(:process_accounts).returns([
      { bitvavo_account_id: @bitvavo_account.id, success: false, error: "boom" }
    ])
    @item.expects(:schedule_account_syncs).never
    DebugLogEntry.expects(:capture).with(has_entries(
      category: "provider_sync_error",
      level: "error",
      provider_key: "bitvavo",
      family: @family,
      metadata: has_entries(bitvavo_item_id: @item.id)
    ))

    error = assert_raises(StandardError) do
      BitvavoItem::Syncer.new(@item).perform_sync(sync)
    end

    assert_equal I18n.t("bitvavo_item.syncer.processing_failed", count: 1), error.message
    assert sync.reload.failed?
    assert_equal error.message, sync.error
  end

  # schedule_account_syncs rescues per account and reports { success: false }
  # instead of raising, so discarding its result let a sync report success
  # while an account kept a stale balance.
  test "fails the sync when scheduling an account's balance sync fails" do
    sync = @item.syncs.create!
    @item.expects(:import_latest_bitvavo_data).returns(success: true)
    @item.expects(:process_accounts).returns([
      { bitvavo_account_id: @bitvavo_account.id, success: true }
    ])
    @item.expects(:schedule_account_syncs).returns([
      { account_id: @account.id, success: false, error: "boom" }
    ])

    error = assert_raises(BitvavoItem::Syncer::ProcessingFailureError) do
      BitvavoItem::Syncer.new(@item).perform_sync(sync)
    end

    assert_equal I18n.t("bitvavo_item.syncer.processing_failed", count: 1), error.message
    assert sync.reload.failed?
  end

  test "propagates per-account processor failures to the syncer" do
    BitvavoAccount::Processor.any_instance.stubs(:process).returns(
      success: false,
      failures: [ { kind: "holding", error: "boom" } ]
    )

    result = @item.process_accounts

    assert_equal false, result.first[:success]
    assert_equal "holding", result.first[:result][:failures].first[:kind]
  end
end

# frozen_string_literal: true

require "test_helper"

class BitvavoItemsControllerTest < ActionDispatch::IntegrationTest
  setup do
    sign_in users(:family_admin)
    SyncJob.stubs(:perform_later)

    @family = families(:dylan_family)
    @existing_item = bitvavo_items(:one)
    bitvavo_items(:requires_update).update!(scheduled_for_deletion: true)
    @second_item = BitvavoItem.create!(
      family: @family,
      name: "Business Bitvavo",
      api_key: "second_bitvavo_key",
      api_secret: "second_bitvavo_secret"
    )
  end

  test "create adds a new bitvavo connection without overwriting existing credentials" do
    existing_key = @existing_item.api_key
    existing_secret = @existing_item.api_secret

    assert_difference "BitvavoItem.count", 1 do
      post bitvavo_items_url, params: {
        bitvavo_item: {
          name: "Joint Bitvavo",
          api_key: "joint_bitvavo_key",
          api_secret: "joint_bitvavo_secret"
        }
      }
    end

    assert_redirected_to settings_providers_path
    assert_equal existing_key, @existing_item.reload.api_key
    assert_equal existing_secret, @existing_item.api_secret
    assert_equal "joint_bitvavo_key", @family.bitvavo_items.find_by!(name: "Joint Bitvavo").api_key
  end

  test "update changes only the selected bitvavo connection" do
    existing_key = @existing_item.api_key

    patch bitvavo_item_url(@second_item), params: {
      bitvavo_item: {
        name: "Renamed Business Bitvavo",
        api_key: "updated_second_key",
        api_secret: "updated_second_secret"
      }
    }

    assert_redirected_to settings_providers_path
    assert_equal existing_key, @existing_item.reload.api_key
    assert_equal "Renamed Business Bitvavo", @second_item.reload.name
    assert_equal "updated_second_key", @second_item.api_key
    assert_equal "updated_second_secret", @second_item.api_secret
  end

  test "blank secret update preserves the selected bitvavo credentials" do
    original_key = @second_item.api_key
    original_secret = @second_item.api_secret

    patch bitvavo_item_url(@second_item), params: {
      bitvavo_item: {
        name: "Renamed Business Bitvavo",
        api_key: "",
        api_secret: ""
      }
    }

    assert_redirected_to settings_providers_path
    assert_equal "Renamed Business Bitvavo", @second_item.reload.name
    assert_equal original_key, @second_item.api_key
    assert_equal original_secret, @second_item.api_secret
  end

  test "create rejects whitespace-only credentials" do
    assert_no_difference "BitvavoItem.count" do
      post bitvavo_items_url, params: {
        bitvavo_item: {
          name: "Blank Bitvavo",
          api_key: "   ",
          api_secret: "\n"
        }
      }
    end

    assert_redirected_to settings_providers_path
    assert_match(/API key can't be blank/i, flash[:alert])
  end

  test "turbo create errors render the provider panel with existing connections" do
    post bitvavo_items_url, params: {
      bitvavo_item: {
        name: "Broken Bitvavo",
        api_key: "   ",
        api_secret: "\n"
      }
    }, as: :turbo_stream

    assert_response :unprocessable_entity
    assert_includes @response.body, "bitvavo-providers-panel"
    assert_includes @response.body, "Api key can&#39;t be blank"
  end

  # Redirecting back to Bank sync collapses the open connection row. The panel
  # root carries the id, so it is replaced rather than nested inside itself.
  test "update from the page re-renders the panel in place" do
    patch bitvavo_item_url(@second_item),
          params: { bitvavo_item: { name: "Renamed Business Bitvavo" } },
          as: :turbo_stream

    assert_turbo_stream action: "replace", target: "bitvavo-providers-panel"
    assert_includes response.body, %(id="bitvavo-providers-panel")
    assert_equal "Renamed Business Bitvavo", @second_item.reload.name
  end

  test "create from the page still reloads Bank sync" do
    post bitvavo_items_url,
         params: { bitvavo_item: { name: "Joint Bitvavo", api_key: "joint_bitvavo_key", api_secret: "joint_bitvavo_secret" } },
         as: :turbo_stream

    assert_redirected_to settings_providers_path
  end

  test "select accounts requires an explicit connection when multiple bitvavo items exist" do
    get select_accounts_bitvavo_items_url, params: { accountable_type: "Crypto" }

    assert_redirected_to settings_providers_path
    assert_equal "Choose a Bitvavo connection in Provider Settings.", flash[:alert]
  end

  test "select accounts leaves the Add Account modal for Settings at the top level" do
    get select_accounts_bitvavo_items_url, params: { accountable_type: "Crypto" }, headers: { "Turbo-Frame" => "modal" }

    # A redirect would be followed inside the frame and the flash lost.
    assert_response :success
    assert_select "turbo-frame#modal turbo-stream[action=redirect][target=?]", settings_providers_path
    assert_equal I18n.t("bitvavo_items.select_accounts.select_connection"), flash[:alert]
  end

  test "select accounts targets selected bitvavo item" do
    get select_accounts_bitvavo_items_url, params: {
      bitvavo_item_id: @second_item.id,
      accountable_type: "Crypto"
    }

    assert_redirected_to setup_accounts_bitvavo_item_path(@second_item, return_to: nil)
  end

  test "select accounts rejects protocol-relative return paths" do
    get select_accounts_bitvavo_items_url, params: {
      bitvavo_item_id: @second_item.id,
      accountable_type: "Crypto",
      return_to: "//evil.example/accounts"
    }

    assert_redirected_to setup_accounts_bitvavo_item_path(@second_item, return_to: nil)
  end

  test "sync only queues a sync for the selected bitvavo item" do
    assert_difference -> { Sync.where(syncable: @second_item).count }, 1 do
      assert_no_difference -> { Sync.where(syncable: @existing_item).count } do
        post sync_bitvavo_item_url(@second_item)
      end
    end

    assert_response :redirect
  end

  # Redirecting back to Bank sync would collapse the open connection row.
  test "sync from the panel re-renders the panel in place" do
    post sync_bitvavo_item_url(@second_item, source: "panel"), as: :turbo_stream

    assert_turbo_stream action: "replace", target: "bitvavo-providers-panel"
    assert_includes response.body, I18n.t("settings.providers.sync_provider_in_progress")
    assert @second_item.reload.syncing?
  end

  test "setup accounts creates crypto exchange account for selected item only" do
    first_account = bitvavo_accounts(:one)
    second_account = @second_item.bitvavo_accounts.create!(
      name: "Second Bitvavo",
      account_id: "combined",
      account_type: "combined",
      currency: "EUR",
      current_balance: 1000
    )
    BitvavoAccount::Processor.any_instance.stubs(:process).returns(nil)

    assert_difference "Account.count", 1 do
      post complete_account_setup_bitvavo_item_url(@second_item), params: {
        selected_accounts: [ second_account.id ]
      }
    end

    assert_redirected_to accounts_path
    assert_nil first_account.reload.current_account
    assert_equal "Crypto", second_account.reload.current_account.accountable_type
    assert_equal "exchange", second_account.current_account.accountable.subtype
  end

  test "link existing account links manual crypto exchange account to selected bitvavo account" do
    manual_account = manual_crypto_exchange_account
    bitvavo_account = @second_item.bitvavo_accounts.create!(
      name: "Bitvavo",
      account_id: "combined",
      account_type: "combined",
      currency: "EUR",
      current_balance: 1000
    )

    assert_difference "AccountProvider.count", 1 do
      post link_existing_account_bitvavo_items_url, params: {
        bitvavo_item_id: @second_item.id,
        account_id: manual_account.id,
        bitvavo_account_id: bitvavo_account.id
      }
    end

    assert_redirected_to accounts_path
    assert_equal manual_account, bitvavo_account.reload.current_account
  end

  test "link existing account requires explicit connection when multiple items exist" do
    account = manual_crypto_exchange_account

    assert_no_difference "AccountProvider.count" do
      post link_existing_account_bitvavo_items_url, params: {
        account_id: account.id,
        bitvavo_account_id: "combined"
      }
    end

    assert_redirected_to settings_providers_path
    assert_equal "Choose a Bitvavo connection before linking accounts.", flash[:alert]
  end

  test "link existing account rejects non crypto accounts" do
    account = @family.accounts.create!(
      name: "Manual Checking",
      balance: 0,
      currency: "EUR",
      accountable: Depository.new
    )
    bitvavo_account = @second_item.bitvavo_accounts.create!(name: "Bitvavo", account_id: "combined", account_type: "combined", currency: "EUR")

    assert_no_difference "AccountProvider.count" do
      post link_existing_account_bitvavo_items_url, params: {
        bitvavo_item_id: @second_item.id,
        account_id: account.id,
        bitvavo_account_id: bitvavo_account.id
      }
    end

    assert_redirected_to account_path(account)
  end

  test "link existing account rejects accounts with existing provider links" do
    account = manual_crypto_exchange_account
    linked_bitvavo_account = bitvavo_accounts(:one)
    AccountProvider.create!(account: account, provider: linked_bitvavo_account)
    bitvavo_account = @second_item.bitvavo_accounts.create!(name: "Bitvavo", account_id: "combined", account_type: "combined", currency: "EUR")

    assert_no_difference "AccountProvider.count" do
      post link_existing_account_bitvavo_items_url, params: {
        bitvavo_item_id: @second_item.id,
        account_id: account.id,
        bitvavo_account_id: bitvavo_account.id
      }
    end

    assert_redirected_to account_path(account)
  end

  test "link existing account rejects bitvavo accounts already linked elsewhere" do
    linked_account = manual_crypto_exchange_account
    available_account = manual_crypto_exchange_account
    bitvavo_account = @second_item.bitvavo_accounts.create!(name: "Bitvavo", account_id: "combined", account_type: "combined", currency: "EUR")
    AccountProvider.create!(account: linked_account, provider: bitvavo_account)

    assert_no_difference "AccountProvider.count" do
      post link_existing_account_bitvavo_items_url, params: {
        bitvavo_item_id: @second_item.id,
        account_id: available_account.id,
        bitvavo_account_id: bitvavo_account.id
      }
    end

    assert_redirected_to account_path(available_account)
  end

  # require_admin! only checks the family role, so the signed-in admin still
  # reaches these actions for an account owned by another member. Ownership is
  # reassigned and shares cleared so the actor has no permission at all:
  # auto_share_with_family! would otherwise grant read_write, which is still
  # short of the :write (owner/full_control) the guard demands.
  test "link existing account rejects an account the admin cannot write" do
    account = manual_crypto_exchange_account
    account.account_shares.destroy_all
    account.update!(owner: users(:family_member))
    bitvavo_account = @second_item.bitvavo_accounts.create!(
      name: "Bitvavo", account_id: "combined", account_type: "combined", currency: "EUR"
    )

    assert_no_difference "AccountProvider.count" do
      post link_existing_account_bitvavo_items_url, params: {
        bitvavo_item_id: @second_item.id,
        account_id: account.id,
        bitvavo_account_id: bitvavo_account.id
      }
    end

    assert_redirected_to accounts_path
    assert_equal "You don't have permission to manage this account", flash[:alert]
    assert_nil bitvavo_account.reload.current_account
  end

  test "select existing account rejects an account the admin cannot write" do
    account = manual_crypto_exchange_account
    account.account_shares.destroy_all
    account.update!(owner: users(:family_member))
    @second_item.bitvavo_accounts.create!(
      name: "Bitvavo", account_id: "combined", account_type: "combined", currency: "EUR"
    )

    get select_existing_account_bitvavo_items_url, params: {
      bitvavo_item_id: @second_item.id,
      account_id: account.id
    }

    assert_redirected_to accounts_path
    assert_equal "You don't have permission to manage this account", flash[:alert]
  end

  # unlink_all! captures a per-account failure on its result rather than
  # raising, so discarding the results scheduled the connection for deletion
  # while accounts were still linked to it.
  test "destroy does not schedule deletion when unlinking an account fails" do
    BitvavoItem.any_instance.stubs(:unlink_all!).returns([
      { provider_account_id: SecureRandom.uuid, name: "Bitvavo", provider_link_ids: [], error: "boom" }
    ])
    BitvavoItem.any_instance.expects(:destroy_later).never

    delete bitvavo_item_url(@second_item)

    assert_redirected_to settings_providers_path
    assert_equal I18n.t("bitvavo_items.destroy.unlink_failed"), flash[:alert]
  end

  test "destroy schedules deletion when every account unlinks cleanly" do
    BitvavoItem.any_instance.stubs(:unlink_all!).returns([
      { provider_account_id: SecureRandom.uuid, name: "Bitvavo", provider_link_ids: [] }
    ])
    BitvavoItem.any_instance.expects(:destroy_later).once

    delete bitvavo_item_url(@second_item)

    assert_redirected_to settings_providers_path
    assert_equal I18n.t("bitvavo_items.destroy.success"), flash[:notice]
  end

  test "select existing account renders selected bitvavo item id" do
    account = manual_crypto_exchange_account
    @second_item.bitvavo_accounts.create!(name: "Bitvavo", account_id: "combined", account_type: "combined", currency: "EUR")

    get select_existing_account_bitvavo_items_url, params: {
      bitvavo_item_id: @second_item.id,
      account_id: account.id
    }

    assert_response :success
    assert_includes @response.body, %(name="bitvavo_item_id")
    assert_includes @response.body, %(value="#{@second_item.id}")
  end

  test "cannot access another family's bitvavo item" do
    other_item = BitvavoItem.create!(
      family: families(:empty),
      name: "Other Bitvavo",
      api_key: "other_key",
      api_secret: "other_secret"
    )

    get setup_accounts_bitvavo_item_url(other_item)

    assert_response :not_found
  end

  test "complete account setup respects return_to parameter" do
    second_account = @second_item.bitvavo_accounts.create!(
      name: "Bitvavo",
      account_id: "combined",
      account_type: "combined",
      currency: "EUR",
      current_balance: 1000
    )
    BitvavoAccount::Processor.any_instance.stubs(:process).returns(nil)

    post complete_account_setup_bitvavo_item_url(@second_item), params: {
      selected_accounts: [ second_account.id ],
      return_to: settings_providers_path
    }

    assert_redirected_to settings_providers_path
  end

  test "complete account setup rejects malicious return_to paths" do
    second_account = @second_item.bitvavo_accounts.create!(
      name: "Bitvavo",
      account_id: "combined",
      account_type: "combined",
      currency: "EUR",
      current_balance: 1000
    )
    BitvavoAccount::Processor.any_instance.stubs(:process).returns(nil)

    post complete_account_setup_bitvavo_item_url(@second_item), params: {
      selected_accounts: [ second_account.id ],
      return_to: "//evil.example/accounts"
    }

    assert_redirected_to accounts_path
  end

  test "complete account setup rejects backslash return_to paths" do
    second_account = @second_item.bitvavo_accounts.create!(
      name: "Bitvavo",
      account_id: "combined",
      account_type: "combined",
      currency: "EUR",
      current_balance: 1000
    )
    BitvavoAccount::Processor.any_instance.stubs(:process).returns(nil)

    post complete_account_setup_bitvavo_item_url(@second_item), params: {
      selected_accounts: [ second_account.id ],
      return_to: "\\evil"
    }

    assert_redirected_to accounts_path
  end

  test "complete account setup rejects encoded separator return_to paths" do
    second_account = @second_item.bitvavo_accounts.create!(
      name: "Bitvavo",
      account_id: "combined",
      account_type: "combined",
      currency: "EUR",
      current_balance: 1000
    )
    BitvavoAccount::Processor.any_instance.stubs(:process).returns(nil)

    post complete_account_setup_bitvavo_item_url(@second_item), params: {
      selected_accounts: [ second_account.id ],
      return_to: "/%2Fevil"
    }

    assert_redirected_to accounts_path
  end

  private

    def manual_crypto_exchange_account
      @family.accounts.create!(
        name: "Manual Crypto",
        balance: 0,
        currency: "EUR",
        accountable: Crypto.create!(subtype: "exchange")
      )
    end
end

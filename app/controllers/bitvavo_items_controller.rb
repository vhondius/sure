# frozen_string_literal: true

class BitvavoItemsController < ApplicationController
  include SafeReturnPath

  before_action :set_bitvavo_item, only: %i[update destroy sync setup_accounts complete_account_setup]
  before_action :require_admin!, only: %i[
    create select_accounts link_accounts select_existing_account link_existing_account
    update destroy sync setup_accounts complete_account_setup
  ]

  # Creates a new Bitvavo connection from the settings panel form, sets its
  # institution branding, and queues the first sync.
  def create
    @bitvavo_item = Current.family.bitvavo_items.build(bitvavo_item_params)
    @bitvavo_item.name ||= t(".default_name")

    if @bitvavo_item.save
      @bitvavo_item.set_bitvavo_institution_defaults!
      @bitvavo_item.sync_later
      redirect_to settings_providers_path, notice: t(".success"), status: :see_other
    else
      render_provider_panel("bitvavo", alert: @bitvavo_item.errors.full_messages.join(", "))
    end
  end

  # Updates a connection's editable fields (name, sync start date, and
  # optionally new credentials).
  def update
    if @bitvavo_item.update(bitvavo_item_params)
      render_provider_panel("bitvavo", notice: t(".success"))
    else
      render_provider_panel("bitvavo", alert: @bitvavo_item.errors.full_messages.join(", "))
    end
  end

  # Unlinks every account from this connection, then schedules the
  # connection itself for asynchronous deletion.
  def destroy
    # unlink_all! captures a per-account failure on the result rather than
    # raising, so discarding the results scheduled the connection for deletion
    # even when accounts were still linked to it -- taking their provider
    # links down with it.
    unlink_results = @bitvavo_item.unlink_all!(dry_run: false)
    if unlink_results.any? { |result| result[:error].present? }
      redirect_to settings_providers_path, alert: t(".unlink_failed")
      return
    end

    @bitvavo_item.destroy_later
    redirect_to settings_providers_path, notice: t(".success")
  end

  # Queues a manual sync, unless one is already running.
  def sync
    @bitvavo_item.sync_later unless @bitvavo_item.syncing?
    return render_provider_panel("bitvavo", notice: t("settings.providers.sync_provider_in_progress")) if provider_panel_form?

    respond_to do |format|
      format.html { redirect_back_or_to settings_providers_path }
      format.json { head :ok }
    end
  end

  # Entry point for adding a new Bitvavo-backed account: resolves which
  # connection to use (from the param, or the family's only credentialed
  # one) and redirects into account setup, or back with a selection prompt
  # when the connection is ambiguous or missing.
  def select_accounts
    account_flow = bitvavo_item_account_flow_context
    bitvavo_item = account_flow[:bitvavo_item]

    unless bitvavo_item
      message = bitvavo_item_selection_message(account_flow[:credentialed_items])
      frame_redirect_to(settings_providers_path, alert: message)
      return
    end

    redirect_to setup_accounts_bitvavo_item_path(bitvavo_item, return_to: safe_return_to_path), status: :see_other
  end

  # Entry point for linking an already-existing manual account to a Bitvavo
  # connection: resolves the connection and redirects into account setup.
  def link_accounts
    bitvavo_item = bitvavo_item_account_flow_context[:bitvavo_item]
    unless bitvavo_item
      redirect_to settings_providers_path, alert: t(".select_connection")
      return
    end

    redirect_to setup_accounts_bitvavo_item_path(bitvavo_item), status: :see_other
  end

  # Renders the dialog for picking which unlinked Bitvavo account to attach
  # to an existing manual Crypto exchange account.
  def select_existing_account
    @account = Current.family.accounts.find(params[:account_id])
    # require_admin! is a family-role check, not an account one: an admin who
    # neither owns this account nor holds full_control on it still reaches
    # here. auto_share_with_family! only grants members read_write, so without
    # this the dialog exposes a co-member's account to be linked.
    return unless require_account_permission!(@account, :write, redirect_path: accounts_path)

    account_flow = bitvavo_item_account_flow_context
    @bitvavo_item = account_flow[:bitvavo_item]

    unless manual_crypto_exchange_account?(@account)
      redirect_to accounts_path, alert: t("bitvavo_items.link_existing_account.errors.only_manual")
      return
    end

    unless @bitvavo_item
      redirect_to settings_providers_path, alert: bitvavo_item_selection_message(account_flow[:credentialed_items])
      return
    end

    @available_bitvavo_accounts = @bitvavo_item.bitvavo_accounts
      .left_joins(:account_provider)
      .where(account_providers: { id: nil })
      .order(:name)

    render :select_existing_account, layout: false
  end

  # Links a chosen unlinked Bitvavo account to an existing manual account
  # and queues a sync so its history imports immediately.
  def link_existing_account
    @account = Current.family.accounts.find(params[:account_id])
    # Must precede the AccountProvider.create! below: family scoping alone
    # would let an admin attach a provider to a co-member's account they only
    # hold read_write on. Same guard as select_existing_account.
    return unless require_account_permission!(@account, :write, redirect_path: accounts_path)

    bitvavo_item = bitvavo_item_account_flow_context[:bitvavo_item]

    unless manual_crypto_exchange_account?(@account)
      return redirect_or_flash_error(t(".errors.only_manual"), account_path(@account))
    end

    unless bitvavo_item
      redirect_to settings_providers_path, alert: t(".select_connection")
      return
    end

    bitvavo_account = bitvavo_item.bitvavo_accounts.find_by(id: params[:bitvavo_account_id])
    unless bitvavo_account
      return redirect_or_flash_error(t(".errors.invalid_bitvavo_account"), account_path(@account))
    end
    # Two locks, outer on @account, because the unique index is on
    # (account_id, provider_type): locking only the bitvavo row lets two
    # requests pick DIFFERENT bitvavo accounts for the SAME @account, both
    # pass their own check, and the second create! raise RecordNotUnique as an
    # unrescued 500. The eligibility check is repeated inside the lock, since
    # manual_crypto_exchange_account? read account_providers before it.
    already_linked = false
    @account.with_lock do
      if @account.reload.account_providers.any?
        already_linked = true
      else
        bitvavo_account.with_lock do
          if bitvavo_account.reload.account_provider.present?
            already_linked = true
          else
            AccountProvider.create!(account: @account, provider: bitvavo_account)
          end
        end
      end
    end

    if already_linked
      return redirect_or_flash_error(t(".errors.bitvavo_account_already_linked"), account_path(@account))
    end

    bitvavo_item.sync_later

    redirect_to accounts_path, notice: t(".success")
  end

  # Renders the dialog listing this connection's not-yet-imported accounts
  # for the user to select from.
  def setup_accounts
    @bitvavo_accounts = unlinked_accounts_for(@bitvavo_item)
  end

  # Creates a Sure account for each selected, still-unlinked Bitvavo
  # account and processes its initial activity. A single account's failure
  # is logged and skipped rather than aborting the rest of the selection;
  # a created account whose provider link fails to save is torn back down
  # instead of left half-set-up.
  def complete_account_setup
    selected_accounts = Array(params[:selected_accounts]).reject(&:blank?)
    return_to = safe_return_to_path
    created_accounts = []
    failed_accounts = 0

    selected_accounts.each do |bitvavo_account_id|
      bitvavo_account = @bitvavo_item.bitvavo_accounts.find_by(id: bitvavo_account_id)
      next unless bitvavo_account

      bitvavo_account.with_lock do
        if bitvavo_account.account_provider.blank?
          account = Account.create_from_bitvavo_account(bitvavo_account)
          provider_link = bitvavo_account.ensure_account_provider!(account)
          provider_link ? created_accounts << account : account.destroy!
        end
      end

      BitvavoAccount::Processor.new(bitvavo_account.reload).process
    rescue StandardError => e
      failed_accounts += 1
      DebugLogEntry.capture(
        category: "provider_sync_error",
        level: "error",
        message: "Failed to setup account for BitvavoAccount: #{e.message}",
        source: self.class.name,
        provider_key: "bitvavo",
        family: @bitvavo_item.family,
        metadata: { bitvavo_account_id: bitvavo_account_id, error_class: e.class.name }
      )
    end

    @bitvavo_item.update!(pending_account_setup: unlinked_accounts_for(@bitvavo_item).exists?)
    @bitvavo_item.sync_later if created_accounts.any?

    notice = if created_accounts.any?
      t(".success", count: created_accounts.count)
    elsif selected_accounts.empty?
      t(".none_selected")
    elsif failed_accounts == selected_accounts.count
      t(".setup_failed", count: failed_accounts)
    else
      t(".no_accounts")
    end

    redirect_to return_to || accounts_path, notice: notice, status: :see_other
  end

  private

    # Loads the connection scoped to the current family, 404ing if it
    # doesn't belong to them.
    def set_bitvavo_item
      @bitvavo_item = Current.family.bitvavo_items.find(params[:id])
    end

    # Permitted connection attributes. Blank credential fields are dropped
    # on update so re-submitting the edit form without touching them doesn't
    # overwrite already-stored credentials with blanks.
    def bitvavo_item_params
      permitted = params.require(:bitvavo_item).permit(:name, :sync_start_date, :api_key, :api_secret)
      if @bitvavo_item&.persisted?
        permitted.delete(:api_key) if permitted[:api_key].blank?
        permitted.delete(:api_secret) if permitted[:api_secret].blank?
      end
      permitted
    end

    # Resolves which connection an account-linking flow should act on: the
    # one named by params[:bitvavo_item_id], or the family's only
    # credentialed connection when there's exactly one and no id was given.
    # Also returns every credentialed connection, for the selection prompt
    # when the target is ambiguous.
    def bitvavo_item_account_flow_context
      credentialed_items = Current.family.bitvavo_items
        .active.credentials_configured.ordered
        .select(&:credentials_configured?)
      item = if params[:bitvavo_item_id].present?
        credentialed_items.find { |candidate| candidate.id.to_s == params[:bitvavo_item_id].to_s }
      elsif credentialed_items.one?
        credentialed_items.first
      end

      { bitvavo_item: item, credentialed_items: credentialed_items }
    end

    # A connection's Bitvavo accounts not yet linked to a Sure account.
    def unlinked_accounts_for(bitvavo_item)
      bitvavo_item.bitvavo_accounts.left_joins(:account_provider).where(account_providers: { id: nil }).order(:name)
    end

    # Explains why no connection could be resolved: ambiguous (multiple
    # connections, none specified) versus none configured at all.
    def bitvavo_item_selection_message(credentialed_items)
      if credentialed_items.count > 1 && params[:bitvavo_item_id].blank?
        t("bitvavo_items.select_accounts.select_connection")
      else
        t("bitvavo_items.select_accounts.no_credentials_configured")
      end
    end

    # Only a manual Crypto exchange account with no existing provider link
    # is eligible to be linked to a Bitvavo account.
    def manual_crypto_exchange_account?(account)
      account.manual_crypto_exchange?
    end

    # Reports an error from a linking action: a flash Turbo Stream for a
    # frame request, or a redirect with an alert otherwise.
    def redirect_or_flash_error(message, fallback_path)
      if turbo_frame_request?
        flash.now[:alert] = message
        render turbo_stream: Array(flash_notification_stream_items)
      else
        redirect_to fallback_path, alert: message
      end
    end
end

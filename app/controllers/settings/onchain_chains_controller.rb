# frozen_string_literal: true

# Operator-added on-chain networks (Onchain::CustomChains). Instance-wide, so
# only someone who manages instance settings may change them.
class Settings::OnchainChainsController < ApplicationController
  guard_feature unless: -> { self_hosted? }

  before_action :ensure_instance_settings_manager

  def create
    entry = Onchain::CustomChains.add!(chain_params)
    redirect_to settings_hosting_path, notice: t(".success", key: entry[:key])
  rescue Onchain::CustomChains::Invalid => e
    redirect_to settings_hosting_path, alert: e.message
  end

  def destroy
    Onchain::CustomChains.remove!(params[:id])
    redirect_to settings_hosting_path, notice: t(".success", key: params[:id])
  rescue Onchain::CustomChains::InUse
    redirect_to settings_hosting_path, alert: t(".in_use", key: params[:id])
  end

  private
    def chain_params
      params.require(:onchain_chain).permit(:family, :key, :symbol, :name, :explorer_url, :prefix, :denom, :decimals, :rest_url)
    end

    def ensure_instance_settings_manager
      redirect_to settings_hosting_path, alert: t("settings.hostings.not_authorized") unless Current.user.manages_instance_settings?
    end
end

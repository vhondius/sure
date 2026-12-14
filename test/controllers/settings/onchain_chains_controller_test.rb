# frozen_string_literal: true

require "test_helper"

class Settings::OnchainChainsControllerTest < ActionDispatch::IntegrationTest
  setup do
    Rails.configuration.stubs(:app_mode).returns(ActiveSupport::StringInquirer.new("self_hosted"))
    Setting.custom_onchain_chains = "[]"
  end

  teardown { Setting.custom_onchain_chains = "[]" }

  test "an instance settings manager adds and removes a network" do
    sign_in users(:family_admin)
    User.any_instance.stubs(:manages_instance_settings?).returns(true)
    Onchain::CustomChains.stubs(:probe!)

    post settings_onchain_chains_url, params: { onchain_chain: { family: "evm", key: "linea", symbol: "ETH", explorer_url: "https://explorer.linea.build" } }
    assert_redirected_to settings_hosting_url
    assert Onchain::Chains.exists?("linea")

    delete settings_onchain_chain_url("linea")
    assert_not Onchain::Chains.exists?("linea")
  end

  test "someone who does not manage the instance cannot add one" do
    sign_in users(:family_admin)
    User.any_instance.stubs(:manages_instance_settings?).returns(false)

    post settings_onchain_chains_url, params: { onchain_chain: { family: "evm", key: "linea", symbol: "ETH", explorer_url: "https://explorer.linea.build" } }

    assert_not Onchain::Chains.exists?("linea")
  end

  test "the hosting page lists the form" do
    sign_in users(:family_admin)
    User.any_instance.stubs(:manages_instance_settings?).returns(true)

    get settings_hosting_url

    assert_response :success
    assert_select "form[action=?]", settings_onchain_chains_path
  end
end

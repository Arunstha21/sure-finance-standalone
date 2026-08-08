require "test_helper"

class Provider::SnaptradeAdapterTest < ActiveSupport::TestCase
  test "supports investment accounts" do
    assert_includes Provider::SnaptradeAdapter.supported_account_types, "Investment"
  end

  test "returns a connection config when family credentials exist" do
    configs = Provider::SnaptradeAdapter.connection_configs(family: families(:dylan_family))

    assert_equal 1, configs.length
    assert_equal "snaptrade", configs.first[:key]
    assert_equal "SnapTrade", configs.first[:name]
  end

  test "does not advertise a connection when family credentials are missing" do
    assert_empty Provider::SnaptradeAdapter.connection_configs(family: families(:inactive_trial))
  end
end

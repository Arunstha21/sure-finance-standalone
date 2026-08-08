# frozen_string_literal: true

require "test_helper"

class MeroShareAccount::ImporterTest < ActiveSupport::TestCase
  setup do
    @user = users(:family_admin)
    @connection, = MeroShareConnection.create_with_pairing_code!(
      family: @user.family,
      user: @user,
      name: "Personal browser"
    )
  end

  test "imports multiple DEMAT accounts into linked NPR investment accounts" do
    accounts = nil

    assert_difference [ "MeroShareAccount.count", "Account.count" ], 2 do
      accounts = importer_for(two_account_payload).import!
    end

    assert_equal 2, accounts.size
    mero_share_account = @connection.mero_share_accounts.find_by!(boid: "1301000000000001")
    sure_account = mero_share_account.linked_account
    holding = sure_account.holdings.find_by!(external_id: "meroshare:#{mero_share_account.id}:NABIL")

    assert sure_account.investment?
    assert_equal "other", sure_account.subtype
    assert_equal "NPR", sure_account.currency
    assert_equal 15_200, sure_account.balance.to_f
    assert_equal 100, holding.qty.to_f
    assert_equal 152, holding.price.to_f
    assert_equal 110, holding.cost_basis.to_f
    assert_equal "provider", holding.cost_basis_source
    assert_equal "XNEP", holding.security.exchange_operating_mic
    assert_equal "NP", holding.security.country_code
    assert holding.security.offline?
  end

  test "keeps a user-locked WACC when later captures provide another value" do
    importer_for(single_account_payload(wacc_rate: 110)).import!

    mero_share_account = @connection.mero_share_accounts.find_by!(boid: "1301000000000001")
    holding = mero_share_account.linked_account.holdings.find_by!(external_id: "meroshare:#{mero_share_account.id}:NABIL")
    holding.set_manual_cost_basis!(125)

    importer_for(single_account_payload(wacc_rate: 160, market_price: 165)).import!

    holding.reload
    assert_equal 125, holding.cost_basis.to_f
    assert_equal "manual", holding.cost_basis_source
    assert holding.cost_basis_locked?
    assert_equal 165, holding.price.to_f
  end

  test "only removes missing provider holdings after a complete snapshot" do
    importer_for(single_account_payload(extra_holding: true)).import!

    mero_share_account = @connection.mero_share_accounts.find_by!(boid: "1301000000000001")
    sure_account = mero_share_account.linked_account
    assert_equal 2, sure_account.holdings.where(account_provider: mero_share_account.account_provider).count

    importer_for(single_account_payload).import!

    assert_equal [ "NABIL" ], sure_account.reload.holdings
      .where(account_provider: mero_share_account.account_provider)
      .joins(:security)
      .pluck("securities.ticker")
  end

  private

    def importer_for(payload)
      MeroShareAccount::Importer.new(@connection, payload)
    end

    def two_account_payload
      {
        snapshot_at: Time.current.iso8601,
        accounts: [
          single_account_payload.fetch(:accounts).first,
          {
            boid: "1301000000000002",
            name: "Family DEMAT",
            currency: "NPR",
            total_value: 7_500,
            complete: true,
            holdings: [
              {
                ticker: "NTC",
                name: "Nepal Telecom",
                quantity: 50,
                market_price: 150,
                market_value: 7_500,
                wacc_rate: 130
              }
            ]
          }
        ]
      }
    end

    def single_account_payload(wacc_rate: 110, market_price: 152, extra_holding: false)
      holdings = [
        {
          ticker: "NABIL",
          name: "Nabil Bank",
          quantity: 100,
          market_price: market_price,
          market_value: market_price * 100,
          wacc_rate: wacc_rate
        }
      ]
      holdings << {
        ticker: "NICA",
        name: "NIC Asia Bank",
        quantity: 20,
        market_price: 400,
        market_value: 8_000,
        wacc_rate: 350
      } if extra_holding

      {
        snapshot_at: Time.current.iso8601,
        accounts: [
          {
            boid: "1301000000000001",
            name: "Personal DEMAT",
            currency: "NPR",
            total_value: holdings.sum { |holding| holding[:market_value] },
            complete: true,
            holdings: holdings
          }
        ]
      }
    end
end

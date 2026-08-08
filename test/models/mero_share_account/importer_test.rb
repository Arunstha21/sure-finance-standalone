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

  test "imports MeroShare transaction history as idempotent cost-basis trades" do
    payload = single_account_payload(transactions: transaction_rows)

    assert_difference "Trade.count", 2 do
      assert_no_difference "Transaction.count" do
        importer_for(payload).import!
      end
    end

    mero_share_account = @connection.mero_share_accounts.find_by!(boid: "1301000000000001")
    entries = mero_share_account.linked_account.entries.where(source: "mero_share").order(:date)

    assert_equal 2, entries.count
    assert entries.all?(&:trade?)
    assert_equal [ "Sell 10.0 shares of NABIL", "Buy 17.0 shares of NABIL" ], entries.pluck(:name)
    assert_equal [ "Sell", "Buy" ], entries.map { |entry| entry.entryable.investment_activity_label }
    assert_equal [ -10, 17 ], entries.map { |entry| entry.entryable.qty.to_f }
    assert_equal [ 110, 110 ], entries.map { |entry| entry.entryable.price.to_f }
    assert_equal [ -1_100, 1_870 ], entries.map { |entry| entry.amount.to_f }
    assert entries.last.mero_share_wacc_estimate?
    assert_equal 1_870, entries.last.display_amount_money.to_f
    assert_equal(-1_100, entries.first.display_amount_money.to_f)
    assert_equal "ON-CR TD:875581 TX:756357 SET:1211002026151", entries.last.notes

    assert_no_difference "Trade.count" do
      importer_for(payload).import!
    end
  end

  test "upgrades generated zero-value MeroShare history to a trade" do
    importer_for(single_account_payload).import!

    mero_share_account = @connection.mero_share_accounts.find_by!(boid: "1301000000000001")
    sure_account = mero_share_account.linked_account
    importer = importer_for(single_account_payload(transactions: transaction_rows))
    transaction = importer.send(:normalized_transactions, transaction_rows).first
    external_id = importer.send(:transaction_external_id, mero_share_account, transaction)
    legacy_entry = sure_account.entries.create!(
      external_id: external_id,
      source: "mero_share",
      name: "Buy 17.0 shares of NABIL",
      amount: 0,
      currency: "NPR",
      date: transaction.fetch(:date),
      entryable: Transaction.new(
        investment_activity_label: "Buy",
        extra: { "meroshare" => { "quantity" => "17.0", "amount_source" => "wacc_estimate" } }
      )
    )

    assert_difference "Trade.count", 2 do
      assert_difference "Transaction.count", -1 do
        importer.import!
      end
    end

    assert_not Entry.exists?(legacy_entry.id)
    entry = sure_account.entries.find_by!(external_id: external_id, source: "mero_share")
    assert entry.trade?
    assert_equal 17, entry.entryable.qty.to_f
    assert_equal 110, entry.entryable.price.to_f
  end

  test "materializes MeroShare quantities into historical holdings and balances" do
    first_purchase_date = Date.current - 5.days
    history_date = first_purchase_date + 1.day
    payload = single_account_payload(transactions: [
      {
        ticker: "NABIL",
        name: "NABIL BANK LIMITED - ORDINARY SHARE",
        quantity: 200,
        credit_quantity: 200,
        history_description: "ON-CR TD:875581 TX:756357 SET:1211002026151",
        transaction_code: "2246",
        wacc_rate: 110,
        estimated_value: 22_000,
        date: first_purchase_date.to_s,
        activity_label: "Buy"
      },
      {
        ticker: "NABIL",
        name: "NABIL BANK LIMITED - ORDINARY SHARE",
        quantity: -100,
        debit_quantity: 100,
        history_description: "SALE TD:875582 TX:756358 SET:1211002026152",
        transaction_code: "2247",
        wacc_rate: 110,
        estimated_value: 11_000,
        date: (history_date + 1.day).to_s,
        activity_label: "Sell"
      }
    ])
    payload.fetch(:accounts).first[:total_value] = 15_200.03
    importer_for(payload).import!

    mero_share_account = @connection.mero_share_accounts.find_by!(boid: "1301000000000001")
    sure_account = mero_share_account.linked_account

    assert_equal 15_200.03, sure_account.current_anchor_balance.to_f
    Balance::Materializer.new(sure_account, strategy: :reverse).materialize_balances

    security = Security.find_by!(ticker: "NABIL", exchange_operating_mic: "XNEP")
    historical_holding = sure_account.holdings.find_by!(
      security: security,
      date: history_date,
      currency: "NPR",
      account_provider_id: nil
    )
    current_holding = sure_account.holdings.find_by!(
      security: security,
      date: Date.current,
      currency: "NPR",
      account_provider_id: mero_share_account.account_provider.id
    )
    historical_balance = sure_account.balances.find_by!(date: history_date, currency: "NPR")

    assert_equal 200, historical_holding.qty.to_f
    assert_equal 22_000, historical_holding.amount.to_f
    assert_equal 15_200, current_holding.amount.to_f
    assert_equal 22_000, historical_balance.end_non_cash_balance.to_f
    assert_equal 0, historical_balance.end_cash_balance.to_f
    assert_equal 22_000, historical_balance.end_balance.to_f
    current_balance = sure_account.balances.find_by!(date: Date.current, currency: "NPR")
    assert_equal 15_200.03, current_balance.end_balance.to_f
    assert_equal 0, current_balance.end_cash_balance.to_f
    assert_equal 15_200.03, current_balance.end_non_cash_balance.to_f
    assert_equal first_purchase_date - 1.day, sure_account.opening_anchor_date
    assert_equal 0, sure_account.opening_anchor_balance.to_f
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

  test "removes all provider holdings when a complete MeroShare snapshot is empty" do
    importer_for(single_account_payload).import!

    mero_share_account = @connection.mero_share_accounts.find_by!(boid: "1301000000000001")
    sure_account = mero_share_account.linked_account
    assert_equal 1, sure_account.holdings.where(account_provider: mero_share_account.account_provider).count

    importer_for(empty_account_payload).import!

    assert_empty sure_account.reload.holdings.where(account_provider: mero_share_account.account_provider)
    assert_equal 0, sure_account.balance.to_f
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

    def single_account_payload(wacc_rate: 110, market_price: 152, extra_holding: false, transactions: [])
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
            holdings: holdings,
            transactions: transactions
          }
        ]
      }
    end

    def transaction_rows
      [
        {
          ticker: "NABIL",
          name: "NABIL BANK LIMITED - ORDINARY SHARE",
          quantity: 17,
          credit_quantity: 17,
          history_description: "ON-CR TD:875581 TX:756357 SET:1211002026151",
          transaction_code: "2246",
          wacc_rate: 110,
          estimated_value: 1870,
          date: "2026-08-07",
          activity_label: "Buy"
        },
        {
          ticker: "NABIL",
          name: "NABIL BANK LIMITED - ORDINARY SHARE",
          quantity: -10,
          debit_quantity: 10,
          history_description: "SALE TD:875582 TX:756358 SET:1211002026152",
          transaction_code: "2247",
          wacc_rate: 110,
          estimated_value: 1100,
          date: "2026-08-06",
          activity_label: "Sell"
        }
      ]
    end

    def empty_account_payload
      payload = single_account_payload
      account = payload.fetch(:accounts).first
      account[:holdings] = []
      account[:total_value] = 0
      payload
    end
end

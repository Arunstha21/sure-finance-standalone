require "test_helper"

class LoanReceivableTest < ActiveSupport::TestCase
  test "is an asset account that tracks principal through transactions" do
    account = families(:dylan_family).accounts.create!(
      owner: users(:family_admin),
      name: "Loan to Kanchu",
      balance: 1000,
      currency: "USD",
      accountable: LoanReceivable.new
    )

    assert account.asset?
    assert_equal :non_cash, account.balance_type
    assert account.transaction_driven_non_cash_balance?
    assert_equal "Money Lent", account.accountable.display_name
  end
end

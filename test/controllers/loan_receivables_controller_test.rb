require "test_helper"

class LoanReceivablesControllerTest < ActionDispatch::IntegrationTest
  include AccountableResourceInterfaceTest

  setup do
    sign_in @user = users(:family_admin)
    @account = families(:dylan_family).accounts.create!(
      owner: @user,
      name: "Loan to Kanchu",
      balance: 1000,
      currency: "USD",
      accountable: LoanReceivable.new
    )
  end

  test "creates a money lent account" do
    assert_difference -> { Account.count } => 1,
      -> { LoanReceivable.count } => 1,
      -> { Valuation.count } => 1,
      -> { Entry.count } => 1 do
      post loan_receivables_path, params: {
        account: {
          name: "Loan to Kanchu",
          balance: 50000,
          currency: "USD",
          institution_name: "Personal lending",
          notes: "Principal only",
          accountable_type: "LoanReceivable"
        }
      }
    end

    created_account = Account.order(:created_at).last

    assert_equal "LoanReceivable", created_account.accountable_type
    assert created_account.asset?
    assert created_account.transaction_driven_non_cash_balance?
    assert_equal 50000, created_account.opening_anchor_balance
    assert_equal "Original principal", created_account.valuations.opening_anchor.first.entry.name
    assert_redirected_to created_account
    assert_equal "Loan receivable account created", flash[:notice]
    assert_enqueued_with(job: SyncJob)
  end

  test "updates a money lent account" do
    assert_no_difference [ "Account.count", "LoanReceivable.count" ] do
      patch loan_receivable_path(@account), params: {
        account: {
          name: "Updated loan to Kanchu",
          balance: 750,
          currency: "USD",
          institution_name: "Updated lending notes",
          notes: "Updated principal",
          accountable_type: "LoanReceivable"
        }
      }
    end

    @account.reload

    assert_equal "Updated loan to Kanchu", @account.name
    assert_equal 750, @account.balance
    assert_equal "Updated lending notes", @account[:institution_name]
    assert_equal "Updated principal", @account[:notes]
    assert_equal "Manual principal update", @account.valuations.reconciliation.first.entry.name
    assert_redirected_to @account
    assert_equal "Loan receivable account updated", flash[:notice]
    assert_enqueued_with(job: SyncJob)
  end
end

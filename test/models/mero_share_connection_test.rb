# frozen_string_literal: true

require "test_helper"

class MeroShareConnectionTest < ActiveSupport::TestCase
  setup do
    @user = users(:family_admin)
    @family = @user.family
    MeroShareConnection.stubs(:encryption_ready?).returns(true)
  end

  test "pairing code is single-use and returns a revocable opaque token" do
    connection, pairing_code = MeroShareConnection.create_with_pairing_code!(
      family: @family,
      user: @user,
      name: "Personal browser"
    )

    result = MeroShareConnection.claim_pairing_code!(
      code: pairing_code,
      extension_name: "Sure MeroShare Connect"
    )

    assert result
    claimed_connection, token = result
    assert_equal connection, claimed_connection
    assert connection.reload.paired?
    assert_nil connection.pairing_code_digest
    assert_nil MeroShareConnection.claim_pairing_code!(code: pairing_code)
    assert_equal connection, MeroShareConnection.find_by_access_token(token)

    connection.revoke!
    assert_nil MeroShareConnection.find_by_access_token(token)
  end

  test "expired pairing code cannot be redeemed" do
    connection, pairing_code = MeroShareConnection.create_with_pairing_code!(
      family: @family,
      user: @user,
      name: "Expired pairing"
    )
    connection.update!(pairing_code_expires_at: 1.second.ago)

    assert_nil MeroShareConnection.claim_pairing_code!(code: pairing_code)
    refute connection.reload.paired?
  end

  test "user must belong to the connection family" do
    other_family = Family.create!(name: "Other family")
    connection = MeroShareConnection.new(family: other_family, user: @user, name: "Wrong family")

    refute connection.valid?
    assert_includes connection.errors[:user], "must belong to the same family as the MeroShare connection"
  end

  test "direct credentials fetch and import a portfolio without persisting authorization" do
    provider_client = mock("mero_share_client")
    provider_client.expects(:portfolio_snapshot).returns(import_payload)
    MeroShare::Client.expects(:new).with(
      client_id: 1287,
      username: "mero-user",
      password: "secret-password"
    ).returns(provider_client)

    connection = nil
    assert_difference [ "MeroShareConnection.count", "MeroShareAccount.count", "Account.count" ], 1 do
      connection = MeroShareConnection.connect_with_credentials!(
        family: @family,
        user: @user,
        capital: { id: 1287, code: "19000", name: "AAKASH CAPITAL LIMITED" },
        username: "mero-user",
        password: "secret-password"
      )
    end

    assert connection.direct_configured?
    assert connection.connected?
    assert_equal 1287, connection.client_id
    assert_equal "19000", connection.dp_code
    assert_equal "AAKASH CAPITAL LIMITED", connection.dp_name
    assert_equal "MeroShare · 19000 · •••• 4896", connection.name
    assert_equal "mero-user", connection.username
    assert_equal "secret-password", connection.password
    assert_nil connection.access_token_digest
    assert connection.last_imported_at.present?
  end

  test "direct credentials cannot be saved without Active Record encryption" do
    MeroShareConnection.stubs(:encryption_ready?).returns(false)
    connection = MeroShareConnection.new(
      family: @family,
      user: @user,
      name: "MeroShare · 19000",
      client_id: 1287,
      dp_code: "19000",
      dp_name: "AAKASH CAPITAL LIMITED",
      username: "mero-user",
      password: "secret-password"
    )

    refute connection.valid?
    assert_includes connection.errors[:base], "Active Record encryption must be configured before saving MeroShare credentials"
  end

  test "multiple direct accounts in one family remain independently synced" do
    first_client = mock("first_mero_share_client")
    first_client.expects(:portfolio_snapshot).returns(
      import_payload(boid: "1301090002224896", ticker: "BGWT", market_price: 556, quantity: 11)
    )
    second_client = mock("second_mero_share_client")
    second_client.expects(:portfolio_snapshot).returns(
      import_payload(boid: "1301090002221111", ticker: "NABIL", market_price: 152, quantity: 100)
    )
    MeroShare::Client.expects(:new).with(
      client_id: 1287,
      username: "first-user",
      password: "first-password"
    ).returns(first_client)
    MeroShare::Client.expects(:new).with(
      client_id: 1287,
      username: "second-user",
      password: "second-password"
    ).returns(second_client)

    connections = []
    assert_difference [ "MeroShareConnection.count", "MeroShareAccount.count", "Account.count" ], 2 do
      connections << connect_direct_account(username: "first-user", password: "first-password")
      connections << connect_direct_account(username: "second-user", password: "second-password")
    end

    first_connection, second_connection = connections
    assert_equal "MeroShare · 19000 · •••• 4896", first_connection.name
    assert_equal "MeroShare · 19000 · •••• 1111", second_connection.name
    assert_equal [ "BGWT" ], holding_tickers(first_connection)
    assert_equal [ "NABIL" ], holding_tickers(second_connection)

    second_sync_client = mock("second_sync_client")
    second_sync_client.expects(:portfolio_snapshot).returns(
      import_payload(boid: "1301090002221111", ticker: "NTC", market_price: 150, quantity: 50)
    )
    second_connection.sync_from_cdsc!(client: second_sync_client)

    assert_equal [ "BGWT" ], holding_tickers(first_connection)
    assert_equal [ "NTC" ], holding_tickers(second_connection)
  end

  test "the same direct login cannot be connected twice in one family" do
    provider_client = mock("mero_share_client")
    provider_client.expects(:portfolio_snapshot).returns(import_payload)
    MeroShare::Client.expects(:new).with(
      client_id: 1287,
      username: "mero-user",
      password: "secret-password"
    ).returns(provider_client)
    connect_direct_account(username: "mero-user", password: "secret-password")

    MeroShare::Client.expects(:new).never
    error = assert_raises ActiveRecord::RecordInvalid do
      connect_direct_account(username: "mero-user", password: "another-password")
    end

    assert_includes error.record.errors[:username], "is already connected for this DP"
  end

  private

    def connect_direct_account(username:, password:)
      MeroShareConnection.connect_with_credentials!(
        family: @family,
        user: @user,
        capital: { id: 1287, code: "19000", name: "AAKASH CAPITAL LIMITED" },
        username: username,
        password: password
      )
    end

    def holding_tickers(connection)
      connection.mero_share_accounts.first.linked_account.holdings
        .joins(:security)
        .order("securities.ticker")
        .pluck("securities.ticker")
    end

    def import_payload(boid: "1301090002224896", ticker: "BGWT", market_price: 556, quantity: 11)
      {
        snapshot_at: Time.current.iso8601,
        accounts: [ {
          boid: boid,
          name: "Personal DEMAT",
          currency: "NPR",
          total_value: market_price * quantity,
          complete: true,
          holdings: [ {
            ticker: ticker,
            name: ticker,
            quantity: quantity,
            market_price: market_price,
            market_value: market_price * quantity,
            wacc_rate: 114.5455
          } ]
        } ]
      }
    end
end

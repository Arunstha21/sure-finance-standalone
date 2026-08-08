# frozen_string_literal: true

require "test_helper"

class MeroShareConnectionsControllerTest < ActionDispatch::IntegrationTest
  setup do
    @user = users(:family_admin)
    sign_in @user
    MeroShareConnection.stubs(:encryption_ready?).returns(true)
    MeroShare::Client.stubs(:capitals).returns(capitals)
  end

  test "admin sees live DP options on the connection form" do
    get new_mero_share_connection_path

    assert_response :success
    assert_select "select[name='mero_share_connection[client_id]']"
    assert_select "option[value='1287']", text: /AAKASH CAPITAL LIMITED/
    assert_select "input[name='mero_share_connection[username]']"
    assert_select "input[name='mero_share_connection[password]']"
  end

  test "admin connects and imports a direct MeroShare portfolio" do
    provider_client = mock("mero_share_client")
    provider_client.expects(:portfolio_snapshot).returns(import_payload)
    MeroShare::Client.expects(:new).with(
      client_id: 1287,
      username: "mero-user",
      password: "secret-password"
    ).returns(provider_client)

    assert_difference [ "MeroShareConnection.count", "MeroShareAccount.count" ], 1 do
      post mero_share_connections_path,
           params: {
             mero_share_connection: {
               client_id: 1287,
               username: "mero-user",
               password: "secret-password"
             }
           }
    end

    connection = @user.family.mero_share_connections.find_by!(client_id: 1287)
    assert_redirected_to mero_share_connection_path(connection)
    assert_equal "19000", connection.dp_code
    assert_equal "AAKASH CAPITAL LIMITED", connection.dp_name
  end

  test "invalid MeroShare credentials do not create a connection" do
    provider_client = mock("mero_share_client")
    provider_client.expects(:portfolio_snapshot).raises(MeroShare::Client::AuthenticationError)
    MeroShare::Client.stubs(:new).returns(provider_client)

    assert_no_difference "MeroShareConnection.count" do
      post mero_share_connections_path,
           params: {
             mero_share_connection: {
               client_id: 1287,
               username: "wrong-user",
               password: "wrong-password"
             }
           }
    end

    assert_response :unprocessable_entity
    assert_select "div", text: /rejected the selected DP, username, or password/
  end

  test "admin can manually sync a direct connection" do
    connection = @user.family.mero_share_connections.create!(
      user: @user,
      name: "MeroShare · 19000",
      client_id: 1287,
      dp_code: "19000",
      dp_name: "AAKASH CAPITAL LIMITED",
      username: "mero-user",
      password: "secret-password"
    )
    MeroShareConnection.any_instance.expects(:sync_from_cdsc!).returns([ mock("account") ])

    post sync_mero_share_connection_path(connection)

    assert_redirected_to mero_share_connection_path(connection)
    assert_equal "MeroShare synced 1 DEMAT account.", flash[:notice]
  end

  private

    def capitals
      [ { "id" => 1287, "code" => "19000", "name" => "AAKASH CAPITAL LIMITED" } ]
    end

    def import_payload
      {
        snapshot_at: Time.current.iso8601,
        accounts: [ {
          boid: "1301090002224896",
          name: "Personal DEMAT",
          currency: "NPR",
          total_value: 6116,
          complete: true,
          holdings: [ {
            ticker: "BGWT",
            name: "Bhagawati Hydropower",
            quantity: 11,
            market_price: 556,
            market_value: 6116,
            wacc_rate: 114.5455
          } ]
        } ]
      }
    end
end

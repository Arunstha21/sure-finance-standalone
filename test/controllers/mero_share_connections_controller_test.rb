# frozen_string_literal: true

require "test_helper"

class MeroShareConnectionsControllerTest < ActionDispatch::IntegrationTest
  setup do
    @user = users(:family_admin)
    sign_in @user
  end

  test "admin can create a one-time pairing code without persisting it in the connection" do
    get new_mero_share_connection_path
    assert_response :success

    assert_difference "MeroShareConnection.count", 1 do
      post mero_share_connections_path,
           params: { mero_share_connection: { name: "Office browser" } }
    end

    assert_response :created
    connection = @user.family.mero_share_connections.find_by!(name: "Office browser")
    assert connection.pairing_code_digest.present?
    assert_select "code", /MS-/

    get mero_share_connection_path(connection)
    assert_response :success
    assert_select "code", count: 0
  end
end

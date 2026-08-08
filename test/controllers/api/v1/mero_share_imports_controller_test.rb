# frozen_string_literal: true

require "test_helper"

class Api::V1::MeroShareImportsControllerTest < ActionDispatch::IntegrationTest
  EXTENSION_ORIGIN = "chrome-extension://abcdefghijklmnopabcdefghijklmnop"

  setup do
    @user = users(:family_admin)
  end

  test "pairs only from a browser-extension origin and only once" do
    _connection, pairing_code = new_connection_with_pairing_code

    post "/api/v1/mero_share/pair",
         params: { pairing_code: pairing_code, extension_name: "Sure MeroShare Connect" },
         as: :json,
         headers: extension_headers

    assert_response :created
    body = JSON.parse(response.body)
    assert body["connection_token"].present?
    assert_equal "Personal browser", body["connection_name"]
    assert_equal EXTENSION_ORIGIN, response.headers["Access-Control-Allow-Origin"]

    post "/api/v1/mero_share/pair",
         params: { pairing_code: pairing_code },
         as: :json,
         headers: extension_headers

    assert_response :unauthorized
  end

  test "rejects a pairing attempt from a web origin" do
    _connection, pairing_code = new_connection_with_pairing_code

    post "/api/v1/mero_share/pair",
         params: { pairing_code: pairing_code },
         as: :json,
         headers: { "Origin" => "https://example.com" }

    assert_response :forbidden
    assert_nil response.headers["Access-Control-Allow-Origin"]
  end

  test "responds to CORS preflight for the extension" do
    options "/api/v1/mero_share/imports",
            headers: extension_headers.merge(
              "Access-Control-Request-Method" => "POST",
              "Access-Control-Request-Headers" => "content-type, x-meroshare-connection"
            )

    assert_response :success
    assert_equal EXTENSION_ORIGIN, response.headers["Access-Control-Allow-Origin"]
    assert_includes response.headers["Access-Control-Allow-Headers"].downcase, "x-meroshare-connection"
  end

  test "imports a read-only portfolio with the paired connection token" do
    _connection, pairing_code = new_connection_with_pairing_code
    token = pair_token(pairing_code)

    assert_difference "MeroShareAccount.count", 1 do
      post "/api/v1/mero_share/imports",
           params: import_payload,
           as: :json,
           headers: extension_headers.merge("X-MeroShare-Connection" => token)
    end

    assert_response :created
    body = JSON.parse(response.body)
    assert_equal 1, body.fetch("imported_accounts").size
    assert_equal "Personal DEMAT", body.fetch("imported_accounts").first.fetch("name")
  end

  test "does not accept a revoked connection token" do
    connection, pairing_code = new_connection_with_pairing_code
    token = pair_token(pairing_code)
    connection.reload.revoke!

    post "/api/v1/mero_share/imports",
         params: import_payload,
         as: :json,
         headers: extension_headers.merge("X-MeroShare-Connection" => token)

    assert_response :unauthorized
  end

  private

    def new_connection_with_pairing_code
      MeroShareConnection.create_with_pairing_code!(
        family: @user.family,
        user: @user,
        name: "Personal browser"
      )
    end

    def pair_token(pairing_code)
      post "/api/v1/mero_share/pair",
           params: { pairing_code: pairing_code, extension_name: "Sure MeroShare Connect" },
           as: :json,
           headers: extension_headers

      assert_response :created
      JSON.parse(response.body).fetch("connection_token")
    end

    def extension_headers
      { "Origin" => EXTENSION_ORIGIN }
    end

    def import_payload
      {
        snapshot_at: Time.current.iso8601,
        accounts: [
          {
            boid: "1301000000000001",
            name: "Personal DEMAT",
            currency: "NPR",
            total_value: 15_200,
            complete: true,
            holdings: [
              {
                ticker: "NABIL",
                name: "Nabil Bank",
                quantity: 100,
                market_price: 152,
                market_value: 15_200,
                wacc_rate: 110
              }
            ]
          }
        ]
      }
    end
end

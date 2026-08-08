# frozen_string_literal: true

require "test_helper"

class MeroShareConnectionTest < ActiveSupport::TestCase
  setup do
    @user = users(:family_admin)
    @family = @user.family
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
end

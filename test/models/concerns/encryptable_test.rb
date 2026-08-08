require "test_helper"

class EncryptableTest < ActiveSupport::TestCase
  test "allows MeroShare models to use Rails-configured encryption" do
    assert MeroShareConnection.encryption_ready?
    assert MeroShareAccount.encryption_ready?
    assert_includes MeroShareConnection.encrypted_attributes, :password
    assert_includes MeroShareAccount.encrypted_attributes, :raw_payload
  end

  test "does not enable encryption for legacy plaintext models" do
    refute_includes User.encrypted_attributes.to_a, :first_name
  end
end

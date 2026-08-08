# frozen_string_literal: true

# A revocable, browser-extension connection for a MeroShare user.
#
# MeroShare credentials never reach Sure. An administrator generates a short-lived
# pairing code while signed in to Sure; the companion extension exchanges it for an
# opaque connection token and can then import only the portfolio snapshot the user
# explicitly captures in their browser.
class MeroShareConnection < ApplicationRecord
  PAIRING_CODE_TTL = 15.minutes

  belongs_to :family
  belongs_to :user
  has_many :mero_share_accounts, dependent: :destroy

  scope :active, -> { where(revoked_at: nil) }
  scope :ordered, -> { order(created_at: :desc) }

  validates :name, presence: true, length: { maximum: 100 }
  validates :pairing_code_digest, uniqueness: true, allow_nil: true
  validates :access_token_digest, uniqueness: true, allow_nil: true
  validate :user_belongs_to_family

  normalizes :name, with: ->(value) { value.to_s.strip.presence }

  class << self
    def create_with_pairing_code!(family:, user:, name: nil)
      transaction do
        connection = create!(family: family, user: user, name: name.presence || "MeroShare")
        [ connection, connection.issue_pairing_code! ]
      end
    end

    # Returns [connection, access_token] only once. Both pairing-code digest and
    # expiry are checked while the row is locked, making concurrent redemption safe.
    def claim_pairing_code!(code:, extension_name: nil)
      normalized_code = code.to_s.strip
      return if normalized_code.blank?

      connection = active.find_by(pairing_code_digest: token_digest(normalized_code))
      return unless connection

      access_token = connection.claim_pairing_code!(
        code: normalized_code,
        extension_name: extension_name
      )
      access_token ? [ connection, access_token ] : nil
    end

    def find_by_access_token(token)
      normalized_token = token.to_s.strip
      return if normalized_token.blank?

      connection = active.find_by(access_token_digest: token_digest(normalized_token))
      return unless connection

      connection.valid_access_token?(normalized_token) ? connection : nil
    end

    # Only digests are persisted. The raw one-time pairing code and extension
    # token are shown/returned exactly once and never stored in the database.
    def token_digest(value)
      Digest::SHA256.hexdigest(value.to_s)
    end
  end

  def paired?
    active? && access_token_digest.present?
  end

  def active?
    revoked_at.nil?
  end

  def issue_pairing_code!
    code = "MS-#{SecureRandom.hex(18).upcase}"

    update!(
      pairing_code_digest: self.class.token_digest(code),
      pairing_code_expires_at: PAIRING_CODE_TTL.from_now
    )

    code
  end

  def revoke!
    update!(
      revoked_at: Time.current,
      access_token_digest: nil,
      pairing_code_digest: nil,
      pairing_code_expires_at: nil
    )
  end

  def masked_name
    name.presence || "MeroShare"
  end

  # Called by the class-level token lookup after a digest match. The raw token
  # is checked again with a constant-time comparison before it is accepted.
  def valid_access_token?(token)
    secure_digest_match?(access_token_digest, token)
  end

  # Called by the class-level pairing-code lookup after a digest match. This is
  # public because the lookup is a class method, but it still refuses expired,
  # already-claimed, or non-matching values while the row is locked.
  def claim_pairing_code!(code:, extension_name: nil)
    with_lock do
      return if pairing_code_expired? || !valid_pairing_code?(code)

      token = SecureRandom.urlsafe_base64(32)
      update!(
        access_token_digest: self.class.token_digest(token),
        pairing_code_digest: nil,
        pairing_code_expires_at: nil,
        paired_at: Time.current,
        extension_name: extension_name.to_s.strip.presence&.first(100)
      )

      token
    end
  end

  private

    def pairing_code_expired?
      pairing_code_expires_at.blank? || pairing_code_expires_at.past?
    end

    def valid_pairing_code?(code)
      secure_digest_match?(pairing_code_digest, code)
    end

    def secure_digest_match?(stored_digest, value)
      return false if stored_digest.blank? || value.blank?

      ActiveSupport::SecurityUtils.secure_compare(
        stored_digest,
        self.class.token_digest(value)
      )
    end

    def user_belongs_to_family
      return if user.blank? || family.blank? || user.family_id == family_id

      errors.add(:user, "must belong to the same family as the MeroShare connection")
    end
end

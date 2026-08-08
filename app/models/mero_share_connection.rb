# frozen_string_literal: true

# A MeroShare connection owned by one Sure family.
#
# Direct connections keep the selected DP and encrypted login credentials so the
# user can refresh a read-only portfolio. The short-lived CDSC authorization value
# is intentionally never persisted. Pairing-token methods remain for existing
# browser-extension connections.
class MeroShareConnection < ApplicationRecord
  include Encryptable

  class << self
    def encryption_ready?
      super || rails_encryption_configured?
    end
  end

  PAIRING_CODE_TTL = 15.minutes

  if encryption_ready?
    encrypts :username, deterministic: true
    encrypts :password
  end

  belongs_to :family
  belongs_to :user
  has_many :mero_share_accounts, dependent: :destroy

  scope :active, -> { where(revoked_at: nil) }
  scope :ordered, -> { order(created_at: :desc) }

  validates :name, presence: true, length: { maximum: 100 }
  validates :pairing_code_digest, uniqueness: true, allow_nil: true
  validates :access_token_digest, uniqueness: true, allow_nil: true
  validates :client_id, numericality: { only_integer: true, greater_than: 0 }, allow_nil: true
  validates :dp_code, format: { with: /\A\d{3,10}\z/ }, allow_blank: true
  validates :dp_name, length: { maximum: 160 }, allow_blank: true
  validates :username, length: { maximum: 100 }, allow_blank: true
  validates :username,
            uniqueness: { scope: %i[family_id client_id], message: "is already connected for this DP" },
            if: :direct_identity_present?
  validates :password, length: { maximum: 255 }, allow_blank: true
  validate :user_belongs_to_family
  validate :direct_credentials_are_complete, if: :direct_configuration_started?
  validate :direct_credentials_are_encrypted, if: :direct_configuration_started?

  normalizes :name, with: ->(value) { value.to_s.strip.presence }
  normalizes :dp_code, with: ->(value) { value.to_s.strip.presence }
  normalizes :dp_name, with: ->(value) { value.to_s.strip.presence }
  normalizes :username, with: ->(value) { value.to_s.strip.presence }

  class << self
    def create_with_pairing_code!(family:, user:, name: nil)
      transaction do
        connection = create!(family: family, user: user, name: name.presence || "MeroShare")
        [ connection, connection.issue_pairing_code! ]
      end
    end

    def connect_with_credentials!(family:, user:, capital:, username:, password:)
      capital = capital.to_h.stringify_keys
      connection = new(
        family: family,
        user: user,
        name: "MeroShare · #{capital.fetch("code", "DP")}".first(100),
        client_id: capital["id"],
        dp_code: capital["code"],
        dp_name: capital["name"],
        username: username,
        password: password
      )
      connection.validate!

      snapshot = connection.fetch_cdsc_snapshot
      connection.name = direct_connection_name(capital, snapshot)

      transaction do
        begin
          connection.save!
        rescue ActiveRecord::RecordNotUnique
          connection.errors.add(:username, "is already connected for this DP")
          raise ActiveRecord::RecordInvalid.new(connection)
        end
        connection.import_snapshot!(snapshot)
      end

      connection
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

    private

      def direct_connection_name(capital, snapshot)
        first_account = Array(snapshot[:accounts] || snapshot["accounts"]).first.to_h.with_indifferent_access
        boid = first_account[:boid].to_s.gsub(/\D/, "")
        account_suffix = " · •••• #{boid.last(4)}" if boid.match?(/\A\d{16}\z/)

        "MeroShare · #{capital.fetch("code", "DP")}#{account_suffix}".first(100)
      end
  end

  def paired?
    active? && access_token_digest.present?
  end

  def direct_configured?
    active? && client_id.present? && dp_code.present? && dp_name.present? && username.present? && password.present?
  end

  def connected?
    direct_configured? || paired?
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
      pairing_code_expires_at: nil,
      client_id: nil,
      dp_code: nil,
      dp_name: nil,
      username: nil,
      password: nil
    )
  end

  def masked_name
    name.presence || "MeroShare"
  end

  def fetch_cdsc_snapshot(client: nil)
    client ||= MeroShare::Client.new(
      client_id: client_id,
      username: username,
      password: password
    )
    client.portfolio_snapshot
  end

  def import_snapshot!(snapshot)
    MeroShareAccount::Importer.new(self, snapshot).import!
  end

  def sync_from_cdsc!(client: nil)
    raise MeroShare::Client::ConfigurationError, "MeroShare credentials are not configured" unless direct_configured?

    import_snapshot!(fetch_cdsc_snapshot(client:))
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

    def direct_configuration_started?
      [ client_id, dp_code, dp_name, username, password ].any?(&:present?)
    end

    def direct_identity_present?
      family_id.present? && client_id.present? && username.present?
    end

    def direct_credentials_are_complete
      errors.add(:client_id, "must be selected") if client_id.blank?
      errors.add(:dp_code, "can't be blank") if dp_code.blank?
      errors.add(:dp_name, "can't be blank") if dp_name.blank?
      errors.add(:username, "can't be blank") if username.blank?
      errors.add(:password, "can't be blank") if password.blank?
    end

    def direct_credentials_are_encrypted
      return if self.class.encryption_ready?

      errors.add(:base, "Active Record encryption must be configured before saving MeroShare credentials")
    end
end

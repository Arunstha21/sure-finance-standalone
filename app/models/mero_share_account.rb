# frozen_string_literal: true

# One DEMAT/BOID portfolio imported through a MeroShareConnection.
class MeroShareAccount < ApplicationRecord
  include Encryptable

  class << self
    def encryption_ready?
      super || rails_encryption_configured?
    end
  end

  # Raw snapshots contain only normalized portfolio/WACC rows. Encrypt them when
  # the instance has Active Record encryption configured, just like other
  # provider payloads.
  encrypts :raw_payload if encryption_ready?

  belongs_to :mero_share_connection

  has_one :account_provider, as: :provider, dependent: :destroy
  has_one :account, through: :account_provider, source: :account
  has_one :linked_account, through: :account_provider, source: :account

  scope :ordered, -> { order(created_at: :desc) }

  validates :boid, presence: true, format: { with: /\A\d{16}\z/ }
  validates :boid, uniqueness: { scope: :mero_share_connection_id }
  validates :name, presence: true, length: { maximum: 120 }
  validates :currency, inclusion: { in: [ "NPR" ] }

  normalizes :boid, with: ->(value) { value.to_s.gsub(/\D/, "").presence }
  normalizes :currency, with: ->(value) { value.to_s.strip.upcase.presence }
  normalizes :name, with: ->(value) { value.to_s.strip.presence }

  def current_account
    linked_account
  end

  def masked_boid
    return "DEMAT" if boid.blank?

    "DEMAT •••• #{boid.last(4)}"
  end

  # Network sync happens at the parent connection. This provider link establishes
  # ownership of holdings imported into the linked Sure investment account.
  def ensure_account_provider!(sure_account = current_account)
    return nil unless sure_account

    provider = account_provider || build_account_provider
    provider.account = sure_account
    provider.save!
    reload_account_provider
    account_provider
  end

  def ensure_linked_account!
    return linked_account if linked_account.present?

    sure_account = Account.create_and_sync(
      {
        family: mero_share_connection.family,
        owner: mero_share_connection.user,
        name: name,
        balance: current_balance || 0,
        cash_balance: 0,
        currency: currency,
        institution_name: "MeroShare",
        institution_domain: "meroshare.cdsc.com.np",
        accountable_type: "Investment",
        accountable_attributes: { subtype: "other" }
      },
      skip_initial_sync: true
    )

    ensure_account_provider!(sure_account)
    sure_account
  end
end

module Encryptable
  extend ActiveSupport::Concern

  class_methods do
    # Helper to detect if ActiveRecord Encryption is configured for this app.
    # This allows encryption to be optional - if not configured, sensitive fields
    # are stored in plaintext (useful for development or legacy deployments).
    def encryption_ready?
      creds_ready = Rails.application.credentials.active_record_encryption.present?
      env_ready = ENV["ACTIVE_RECORD_ENCRYPTION_PRIMARY_KEY"].present? &&
                  ENV["ACTIVE_RECORD_ENCRYPTION_DETERMINISTIC_KEY"].present? &&
                  ENV["ACTIVE_RECORD_ENCRYPTION_KEY_DERIVATION_SALT"].present?
      creds_ready || env_ready
    end

    # Some models opt into Rails-configured encryption explicitly. Keep this
    # separate from encryption_ready? so legacy plaintext models are not
    # silently switched to encrypted attributes when keys are auto-generated.
    def rails_encryption_configured?
      config = Rails.application.config.active_record.encryption
      %i[primary_key deterministic_key key_derivation_salt].all? do |key|
        config.public_send(key).present?
      end
    rescue ActiveRecord::Encryption::Errors::Configuration
      false
    end
  end
end

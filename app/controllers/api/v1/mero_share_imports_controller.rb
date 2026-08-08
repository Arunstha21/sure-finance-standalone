# frozen_string_literal: true

# Token-authenticated endpoint used only by the Sure MeroShare Connect browser
# extension. It intentionally bypasses the broader API-key/OAuth surface and
# accepts requests exclusively from extension origins.
class Api::V1::MeroShareImportsController < ApplicationController
  MAX_PAYLOAD_BYTES = 1.megabyte
  CHROME_EXTENSION_ORIGIN = /\Achrome-extension:\/\/[a-p]{32}\z/
  FIREFOX_EXTENSION_ORIGIN = /\Amoz-extension:\/\/[a-z0-9-]+\z/i

  skip_authentication
  skip_before_action :verify_authenticity_token
  skip_before_action :require_onboarding_and_upgrade

  before_action :force_json_response
  before_action :require_extension_origin!
  before_action :reject_oversized_payload!, unless: -> { request.options? }
  before_action :authenticate_connection!, only: :import, unless: -> { request.options? }

  def pair
    return head :no_content if request.options?

    result = MeroShareConnection.claim_pairing_code!(
      code: params[:pairing_code],
      extension_name: params[:extension_name]
    )

    unless result
      return render json: { error: "invalid_pairing_code", message: "The pairing code is invalid or expired." }, status: :unauthorized
    end

    connection, access_token = result
    render json: {
      connection_token: access_token,
      connection_name: connection.masked_name,
      paired_at: connection.paired_at.iso8601
    }, status: :created
  end

  def import
    return head :no_content if request.options?

    accounts = MeroShareAccount::Importer.new(@mero_share_connection, import_payload).import!

    render json: {
      imported_accounts: accounts.map do |account|
        mero_share_account = account.account_providers
          .includes(:provider)
          .find_by(provider_type: "MeroShareAccount")
          &.provider

        {
          id: account.id,
          name: account.name,
          last_imported_at: mero_share_account&.last_imported_at&.iso8601
        }
      end
    }, status: :created
  rescue MeroShareAccount::Importer::InvalidSnapshot => e
    Rails.logger.info("MeroShare import rejected connection=#{@mero_share_connection&.id} reason=#{e.message}")
    render json: { error: "invalid_snapshot", message: e.message }, status: :unprocessable_entity
  rescue ActiveRecord::RecordInvalid => e
    Rails.logger.warn("MeroShare import failed validation connection=#{@mero_share_connection&.id} errors=#{e.record.errors.full_messages.join(', ')}")
    render json: { error: "validation_failed", message: "The MeroShare snapshot could not be saved." }, status: :unprocessable_entity
  end

  private

    def force_json_response
      request.format = :json
    end

    def require_extension_origin!
      origin = request.headers["Origin"].to_s
      unless extension_origin?(origin)
        render json: { error: "invalid_origin", message: "This endpoint is available only to the Sure MeroShare browser extension." }, status: :forbidden
        return
      end

      response.headers["Access-Control-Allow-Origin"] = origin
      response.headers["Access-Control-Allow-Methods"] = "POST, OPTIONS"
      response.headers["Access-Control-Allow-Headers"] = "Content-Type, X-MeroShare-Connection"
      response.headers["Access-Control-Max-Age"] = "600"
      response.headers["Vary"] = [ response.headers["Vary"], "Origin" ].compact.join(", ")
    end

    def extension_origin?(origin)
      origin.match?(CHROME_EXTENSION_ORIGIN) || origin.match?(FIREFOX_EXTENSION_ORIGIN)
    end

    def reject_oversized_payload!
      return unless request.content_length.to_i > MAX_PAYLOAD_BYTES

      render json: { error: "payload_too_large", message: "The captured portfolio is too large to import." }, status: :payload_too_large
    end

    def authenticate_connection!
      @mero_share_connection = MeroShareConnection.find_by_access_token(
        request.headers["X-MeroShare-Connection"]
      )
      return if @mero_share_connection

      render json: { error: "unauthorized", message: "The MeroShare connection token is invalid or revoked." }, status: :unauthorized
    end

    def import_payload
      params.permit(
        :snapshot_at,
        accounts: [
          :boid,
          :name,
          :currency,
          :total_value,
          :complete,
          holdings: [ :ticker, :name, :quantity, :market_price, :market_value, :wacc_rate ]
        ]
      ).to_h
    end
end

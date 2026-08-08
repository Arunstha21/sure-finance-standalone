# frozen_string_literal: true

class MeroShareConnectionsController < ApplicationController
  layout "settings"

  before_action :require_admin!
  before_action :set_mero_share_connection, only: %i[show sync destroy]

  def new
    @mero_share_connection = Current.family.mero_share_connections.build
    load_capitals
    set_breadcrumbs
  end

  def create
    @mero_share_connection = Current.family.mero_share_connections.build(
      user: Current.user,
      client_id: mero_share_connection_params[:client_id],
      username: mero_share_connection_params[:username]
    )
    load_capitals
    capital = @capitals.find { |candidate| candidate.fetch("id") == @mero_share_connection.client_id }
    unless capital
      @mero_share_connection.errors.add(:client_id, "must be selected from the current DP list")
      set_breadcrumbs
      return render :new, status: :unprocessable_entity
    end

    @mero_share_connection = MeroShareConnection.connect_with_credentials!(
      family: Current.family,
      user: Current.user,
      capital: capital,
      username: mero_share_connection_params[:username],
      password: mero_share_connection_params[:password]
    )

    redirect_to mero_share_connection_path(@mero_share_connection),
                notice: "MeroShare connected and portfolio imported.",
                status: :see_other
  rescue ActiveRecord::RecordInvalid => e
    @mero_share_connection = e.record if e.record.is_a?(MeroShareConnection)
    unless @mero_share_connection.errors.any?
      @mero_share_connection.errors.add(:base, provider_error_message(e))
    end
    load_capitals if @capitals.blank?
    set_breadcrumbs
    render :new, status: :unprocessable_entity
  rescue MeroShare::Client::Error, MeroShareAccount::Importer::InvalidSnapshot => e
    Rails.logger.warn("MeroShare connection failed error=#{e.class.name}")
    @mero_share_connection.errors.add(:base, provider_error_message(e))
    load_capitals if @capitals.blank?
    set_breadcrumbs
    render :new, status: :unprocessable_entity
  end

  def show
    set_breadcrumbs
  end

  def sync
    accounts = @mero_share_connection.sync_from_cdsc!
    redirect_to mero_share_connection_path(@mero_share_connection),
                notice: "MeroShare synced #{helpers.pluralize(accounts.size, "DEMAT account")}.",
                status: :see_other
  rescue MeroShare::Client::Error, MeroShareAccount::Importer::InvalidSnapshot, ActiveRecord::RecordInvalid => e
    Rails.logger.warn("MeroShare sync failed connection=#{@mero_share_connection.id} error=#{e.class.name}")
    redirect_to mero_share_connection_path(@mero_share_connection),
                alert: provider_error_message(e),
                status: :see_other
  end

  def destroy
    @mero_share_connection.destroy!
    redirect_to settings_providers_path,
                notice: "MeroShare connection and saved credentials removed. Imported Sure accounts and history were kept.",
                status: :see_other
  end

  private

    def set_mero_share_connection
      @mero_share_connection = Current.family.mero_share_connections
        .includes(:mero_share_accounts)
        .find(params[:id])
    end

    def mero_share_connection_params
      params.require(:mero_share_connection).permit(:client_id, :username, :password)
    end

    def load_capitals
      @credentials_encryption_ready = MeroShareConnection.encryption_ready?
      @capitals = MeroShare::Client.capitals
    rescue MeroShare::Client::Error => e
      Rails.logger.warn("Could not load MeroShare DP list error=#{e.class.name}")
      @capitals = []
      @capital_error = "The MeroShare DP list is temporarily unavailable. Please try again."
    end

    def provider_error_message(error)
      case error
      when MeroShare::Client::AuthenticationError
        "MeroShare rejected the selected DP, username, or password. Please check them and try again."
      when MeroShare::Client::ProviderUnavailable
        "MeroShare is temporarily unavailable. Please try again shortly."
      when MeroShare::Client::ConfigurationError
        "Select your DP and enter your MeroShare username and password."
      when MeroShare::Client::InvalidResponse, MeroShareAccount::Importer::InvalidSnapshot
        "MeroShare returned portfolio data Sure could not safely import. Please try again or report the issue."
      else
        "The MeroShare portfolio could not be imported. Please try again."
      end
    end

    def set_breadcrumbs
      @breadcrumbs = [
        [ "Home", root_path ],
        [ "Sync Providers", settings_providers_path ],
        [ "MeroShare", nil ]
      ]
    end
end

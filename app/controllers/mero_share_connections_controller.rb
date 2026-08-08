# frozen_string_literal: true

class MeroShareConnectionsController < ApplicationController
  layout "settings"

  before_action :require_admin!
  before_action :set_mero_share_connection, only: %i[show destroy]

  def new
    @mero_share_connection = Current.family.mero_share_connections.build(name: "My MeroShare")
    set_breadcrumbs
  end

  def create
    @mero_share_connection, @pairing_code = MeroShareConnection.create_with_pairing_code!(
      family: Current.family,
      user: Current.user,
      name: mero_share_connection_params[:name]
    )
    set_breadcrumbs

    # Render directly so the one-time code is not copied into a URL, log entry,
    # or long-lived flash message. Refreshing this page intentionally hides it.
    render :show, status: :created
  rescue ActiveRecord::RecordInvalid => e
    @mero_share_connection = e.record
    set_breadcrumbs
    render :new, status: :unprocessable_entity
  end

  def show
    set_breadcrumbs
  end

  def destroy
    @mero_share_connection.destroy!
    redirect_to settings_providers_path,
                notice: "MeroShare connection removed. Imported Sure accounts and history were kept.",
                status: :see_other
  end

  private

    def set_mero_share_connection
      @mero_share_connection = Current.family.mero_share_connections
        .includes(:mero_share_accounts)
        .find(params[:id])
    end

    def mero_share_connection_params
      params.require(:mero_share_connection).permit(:name)
    end

    def set_breadcrumbs
      @breadcrumbs = [
        [ "Home", root_path ],
        [ "Sync Providers", settings_providers_path ],
        [ "MeroShare", nil ]
      ]
    end
end

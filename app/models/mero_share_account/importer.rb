# frozen_string_literal: true

# Imports an explicitly captured MeroShare portfolio into Sure. It intentionally
# has no MeroShare HTTP client: authentication and page access remain in the
# user's browser, and this service accepts only the already-visible snapshot.
class MeroShareAccount::Importer
  class InvalidSnapshot < StandardError; end

  MAX_ACCOUNTS = 20
  MAX_HOLDINGS_PER_ACCOUNT = 1_000
  NEPSE_MIC = "XNEP"
  NEPAL_COUNTRY_CODE = "NP"
  CURRENCY = "NPR"

  def initialize(connection, payload)
    @connection = connection
    @payload = payload.to_h.deep_stringify_keys
  end

  def import!
    snapshots = @payload["accounts"]
    raise InvalidSnapshot, "At least one DEMAT account is required" unless snapshots.is_a?(Array) && snapshots.any?
    raise InvalidSnapshot, "Too many DEMAT accounts in one import" if snapshots.size > MAX_ACCOUNTS

    imported_accounts = []

    MeroShareConnection.transaction do
      snapshots.each do |snapshot|
        imported_accounts << import_account!(snapshot)
      end

      @connection.update!(last_imported_at: Time.current)
    end

    imported_accounts.each(&:broadcast_sync_complete)
    imported_accounts
  end

  private

    attr_reader :connection

    def import_account!(raw_snapshot)
      snapshot = raw_snapshot.to_h.deep_stringify_keys
      boid = normalized_boid(snapshot["boid"])
      currency = normalized_currency(snapshot["currency"])
      holdings = normalized_holdings(snapshot["holdings"])
      total_value = total_value_for(snapshot, holdings)

      mero_share_account = connection.mero_share_accounts.find_or_initialize_by(boid: boid)
      mero_share_account.assign_attributes(
        name: snapshot["name"].to_s.strip.presence || "MeroShare DEMAT •••• #{boid.last(4)}",
        currency: currency,
        current_balance: total_value,
        raw_payload: stored_snapshot(snapshot, holdings),
        last_imported_at: Time.current
      )
      mero_share_account.save!

      sure_account = mero_share_account.ensure_linked_account!
      account_provider = mero_share_account.ensure_account_provider!(sure_account)
      update_account_balance!(sure_account, total_value, currency)

      adapter = Account::ProviderImportAdapter.new(sure_account)
      external_ids = holdings.map do |holding|
        import_holding!(adapter, account_provider, mero_share_account, holding)
      end

      prune_missing_holdings!(sure_account, account_provider, external_ids) if complete_snapshot?(snapshot)
      sure_account
    end

    def normalized_boid(value)
      boid = value.to_s.gsub(/\D/, "")
      raise InvalidSnapshot, "A 16-digit BOID is required" unless boid.match?(/\A\d{16}\z/)

      boid
    end

    def normalized_currency(value)
      currency = value.to_s.strip.upcase.presence || CURRENCY
      raise InvalidSnapshot, "MeroShare snapshots must use NPR" unless currency == CURRENCY

      currency
    end

    def normalized_holdings(value)
      raise InvalidSnapshot, "Holdings must be an array" unless value.is_a?(Array)
      raise InvalidSnapshot, "Too many holdings in one DEMAT account" if value.size > MAX_HOLDINGS_PER_ACCOUNT

      holdings = value.map.with_index do |raw_holding, index|
        normalize_holding(raw_holding, index: index + 1)
      end

      tickers = holdings.map { |holding| holding.fetch(:ticker) }
      raise InvalidSnapshot, "Duplicate scrips are not allowed in one snapshot" if tickers.uniq.size != tickers.size

      holdings
    end

    def normalize_holding(raw_holding, index:)
      holding = raw_holding.to_h.deep_stringify_keys
      ticker = holding["ticker"].to_s.strip.upcase
      unless ticker.match?(/\A[A-Z0-9][A-Z0-9.\-]{0,31}\z/)
        raise InvalidSnapshot, "Holding #{index} has an invalid scrip"
      end

      quantity = decimal_for(holding["quantity"], field: "quantity for #{ticker}")
      market_value = decimal_for(holding["market_value"], field: "market value for #{ticker}", required: false)
      market_price = decimal_for(holding["market_price"], field: "market price for #{ticker}", required: false)

      if market_value.nil? && market_price.nil?
        raise InvalidSnapshot, "Holding #{ticker} needs a market price or market value"
      end

      market_value ||= quantity * market_price
      market_price ||= quantity.positive? ? market_value / quantity : 0
      wacc_rate = decimal_for(holding["wacc_rate"], field: "WACC rate for #{ticker}", required: false)

      {
        ticker: ticker,
        name: holding["name"].to_s.strip.presence || ticker,
        quantity: quantity,
        market_price: market_price,
        market_value: market_value,
        wacc_rate: wacc_rate
      }
    end

    def total_value_for(snapshot, holdings)
      supplied_value = decimal_for(snapshot["total_value"], field: "total value", required: false)
      supplied_value || holdings.sum(BigDecimal("0")) { |holding| holding.fetch(:market_value) }
    end

    def decimal_for(value, field:, required: true)
      return nil if !required && value.blank?
      raise InvalidSnapshot, "#{field.capitalize} is required" if value.blank?

      decimal = BigDecimal(value.to_s.delete(",").strip)
      raise InvalidSnapshot, "#{field.capitalize} must be a finite non-negative number" unless decimal.finite? && decimal >= 0

      decimal
    rescue ArgumentError
      raise InvalidSnapshot, "#{field.capitalize} must be a number"
    end

    def stored_snapshot(snapshot, holdings)
      {
        "captured_at" => snapshot["snapshot_at"].to_s.presence,
        "complete" => complete_snapshot?(snapshot),
        "holdings" => holdings.map do |holding|
          holding.stringify_keys.transform_values { |value| value.is_a?(BigDecimal) ? value.to_s("F") : value }
        end
      }.compact
    end

    def update_account_balance!(sure_account, total_value, currency)
      sure_account.update!(currency: currency, cash_balance: 0)
      result = sure_account.set_current_balance(total_value)
      return if result.success?

      raise InvalidSnapshot, "Could not update the Sure account balance"
    end

    def import_holding!(adapter, account_provider, mero_share_account, holding)
      security = find_or_create_security!(holding)
      external_id = "meroshare:#{mero_share_account.id}:#{holding.fetch(:ticker)}"

      adapter.import_holding(
        security: security,
        quantity: holding.fetch(:quantity),
        amount: holding.fetch(:market_value),
        currency: CURRENCY,
        date: Date.current,
        price: holding.fetch(:market_price),
        cost_basis: holding.fetch(:wacc_rate),
        external_id: external_id,
        source: "mero_share",
        account_provider_id: account_provider.id,
        delete_future_holdings: false
      )

      external_id
    end

    def find_or_create_security!(holding)
      security = Security.find_or_initialize_by(
        ticker: holding.fetch(:ticker),
        exchange_operating_mic: NEPSE_MIC
      )

      security.name = holding.fetch(:name) if security.name.blank?
      security.country_code ||= NEPAL_COUNTRY_CODE
      security.offline = true if security.new_record?
      security.save! if security.changed?
      security
    end

    # A complete capture is allowed to remove stale provider-owned holdings, but
    # never deletes a position the user explicitly locked or remapped in Sure.
    def prune_missing_holdings!(sure_account, account_provider, imported_external_ids)
      sure_account.holdings
        .where(account_provider_id: account_provider.id, cost_basis_locked: false, security_locked: false)
        .where.not(external_id: imported_external_ids)
        .destroy_all
    end

    def complete_snapshot?(snapshot)
      ActiveModel::Type::Boolean.new.cast(snapshot["complete"])
    end
end

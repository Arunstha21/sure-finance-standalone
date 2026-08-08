# frozen_string_literal: true

# Validates and imports a normalized MeroShare portfolio snapshot into Sure.
# Network access stays in MeroShare::Client so extension imports and direct CDSC
# imports pass through the same validation and account-mapping boundary.
class MeroShareAccount::Importer
  class InvalidSnapshot < StandardError; end

  MAX_ACCOUNTS = 20
  MAX_HOLDINGS_PER_ACCOUNT = 1_000
  MAX_TRANSACTIONS_PER_ACCOUNT = 10_000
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
      transactions = normalized_transactions(snapshot["transactions"])
      total_value = total_value_for(snapshot, holdings)

      mero_share_account = connection.mero_share_accounts.find_or_initialize_by(boid: boid)
      mero_share_account.assign_attributes(
        name: snapshot["name"].to_s.strip.presence || "MeroShare DEMAT •••• #{boid.last(4)}",
        currency: currency,
        current_balance: total_value,
        raw_payload: stored_snapshot(snapshot, holdings, transactions),
        last_imported_at: Time.current
      )
      mero_share_account.save!

      sure_account = mero_share_account.ensure_linked_account!
      account_provider = mero_share_account.ensure_account_provider!(sure_account)
      ensure_history_opening_anchor!(sure_account, transactions)
      update_account_balance!(sure_account, total_value, currency)

      adapter = Account::ProviderImportAdapter.new(sure_account)
      external_ids = holdings.map do |holding|
        import_holding!(adapter, account_provider, mero_share_account, holding)
      end

      transactions.each do |transaction|
        import_transaction!(adapter, mero_share_account, transaction)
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

    def normalized_transactions(value)
      return [] if value.nil?
      raise InvalidSnapshot, "Transactions must be an array" unless value.is_a?(Array)
      raise InvalidSnapshot, "Too many transactions in one DEMAT account" if value.size > MAX_TRANSACTIONS_PER_ACCOUNT

      value.map.with_index do |raw_transaction, index|
        normalize_transaction(raw_transaction, index: index + 1)
      end
    end

    def normalize_transaction(raw_transaction, index:)
      unless raw_transaction.is_a?(Hash)
        raise InvalidSnapshot, "Transaction #{index} must be an object"
      end

      transaction = raw_transaction.to_h.deep_stringify_keys
      ticker = transaction["ticker"].to_s.strip.upcase
      unless ticker.match?(/\A[A-Z0-9][A-Z0-9.\-]{0,31}\z/)
        raise InvalidSnapshot, "Transaction #{index} has an invalid scrip"
      end

      quantity = decimal_for(
        transaction["quantity"],
        field: "quantity for transaction #{index}",
        non_negative: false
      )
      wacc_rate = decimal_for(transaction["wacc_rate"], field: "WACC rate for transaction #{index}", required: false)
      estimated_value = decimal_for(transaction["estimated_value"], field: "estimated value for transaction #{index}", required: false)
      date = Date.parse(transaction["date"].to_s)
      activity_label = transaction["activity_label"].to_s.strip.presence
      activity_label ||= if quantity.negative?
        "Sell"
      elsif quantity.positive?
        "Buy"
      else
        "Other"
      end
      unless Transaction::ACTIVITY_LABELS.include?(activity_label)
        activity_label = "Other"
      end

      {
        ticker: ticker,
        name: transaction["name"].to_s.strip.presence || ticker,
        quantity: quantity,
        credit_quantity: decimal_for(transaction["credit_quantity"], field: "credit quantity for transaction #{index}", required: false),
        debit_quantity: decimal_for(transaction["debit_quantity"], field: "debit quantity for transaction #{index}", required: false),
        balance_after: decimal_for(transaction["balance_after"], field: "balance after transaction #{index}", required: false),
        history_description: transaction["history_description"].to_s.strip.presence,
        transaction_code: transaction["transaction_code"].to_s.strip.presence,
        wacc_rate: wacc_rate,
        estimated_value: estimated_value,
        date: date,
        activity_label: activity_label
      }.compact
    rescue ArgumentError
      raise InvalidSnapshot, "Transaction #{index} has an invalid date"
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

    def decimal_for(value, field:, required: true, non_negative: true)
      return nil if !required && (value.blank? || value.to_s.strip == "-")
      raise InvalidSnapshot, "#{field.capitalize} is required" if value.blank?

      decimal = BigDecimal(value.to_s.delete(",").strip)
      valid_decimal = decimal.finite? && (non_negative ? decimal >= 0 : true)
      raise InvalidSnapshot, "#{field.capitalize} must be a finite #{non_negative ? 'non-negative ' : ''}number" unless valid_decimal

      decimal
    rescue ArgumentError
      raise InvalidSnapshot, "#{field.capitalize} must be a number"
    end

    def stored_snapshot(snapshot, holdings, transactions)
      {
        "captured_at" => snapshot["snapshot_at"].to_s.presence,
        "complete" => complete_snapshot?(snapshot),
        "holdings" => holdings.map do |holding|
          holding.stringify_keys.transform_values { |value| value.is_a?(BigDecimal) ? value.to_s("F") : value }
        end,
        "transactions" => transactions.map do |transaction|
          transaction.stringify_keys.transform_values { |value| value.is_a?(BigDecimal) || value.is_a?(Date) ? value.to_s : value }
        end
      }.compact
    end

    def update_account_balance!(sure_account, total_value, currency)
      sure_account.update!(currency: currency, cash_balance: 0)
      result = sure_account.set_current_balance(total_value)
      return if result.success?

      raise InvalidSnapshot, "Could not update the Sure account balance"
    end

    # A dated quantity history starts from an empty provider portfolio. The
    # reverse balance calculator needs an explicit anchor to know that it must
    # stop carrying today's holdings backwards before the first CDSC event.
    # The account is provider-created, so its unprotected default anchor is
    # replaced; a user-protected anchor remains untouched.
    def ensure_history_opening_anchor!(sure_account, transactions)
      return if transactions.empty?

      history_start = transactions.min_by { |transaction| transaction.fetch(:date) }.fetch(:date) - 1.day
      opening_anchor = sure_account.valuations.opening_anchor.includes(:entry).first
      return if opening_anchor&.entry&.protected_from_sync?
      return if opening_anchor&.entry&.date == history_start && opening_anchor.entry.amount.zero?

      if opening_anchor
        opening_anchor.entry.update!(date: history_start, amount: 0)
        return
      end

      result = sure_account.set_opening_anchor_balance(balance: 0, date: history_start)
      return if result.success?

      raise InvalidSnapshot, "Could not set the MeroShare history opening balance"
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

    def import_transaction!(adapter, mero_share_account, transaction)
      quantity = transaction.fetch(:quantity)
      external_id = transaction_external_id(mero_share_account, transaction)
      return unless prepare_history_entry_for_trade!(adapter.account, external_id)

      # CDSC provides a complete dated quantity history, which lets Sure rebuild
      # the portfolio timeline. It does not provide each execution price, so use
      # the current WACC as an explicitly estimated cost basis for that timeline.
      # The current provider holding remains authoritative for today's value.
      price = transaction[:wacc_rate] || BigDecimal("0")
      security = find_or_create_security!(transaction)

      entry = adapter.import_trade(
        external_id: external_id,
        security: security,
        quantity: quantity,
        price: price,
        amount: quantity * price,
        currency: CURRENCY,
        date: transaction.fetch(:date),
        name: transaction_name(transaction),
        source: "mero_share",
        activity_label: transaction.fetch(:activity_label)
      )
      entry.enrich_attribute(:notes, transaction[:history_description], source: "mero_share") if transaction[:history_description]
    end

    # Versions of the importer before trade-backed MeroShare history created
    # zero-value Transaction records. Those records have no accounting value,
    # so replace only unmodified provider-owned rows with equivalent Trades.
    # User-protected records are left intact rather than being overwritten.
    def prepare_history_entry_for_trade!(sure_account, external_id)
      existing_entry = sure_account.entries.find_by(external_id: external_id, source: "mero_share")
      return true unless existing_entry
      return true if existing_entry.trade?

      unless existing_entry.mero_share_transaction? && existing_entry.amount.zero?
        Rails.logger.warn(
          "Skipping MeroShare history trade import for account=#{sure_account.id} " \
          "external_id=#{external_id}: existing entry is not a generated zero-value history record"
        )
        return false
      end

      if existing_entry.protected_from_sync?
        Rails.logger.info(
          "Preserving user-protected MeroShare history entry account=#{sure_account.id} " \
          "external_id=#{external_id}"
        )
        return false
      end

      existing_entry.destroy!
      true
    end

    def transaction_name(transaction)
      label = transaction.fetch(:activity_label)
      quantity = transaction.fetch(:quantity).abs.to_s("F")
      "#{label} #{quantity} shares of #{transaction.fetch(:ticker)}"
    end

    def transaction_external_id(mero_share_account, transaction)
      fingerprint = Digest::SHA256.hexdigest(
        transaction.values_at(
          :date,
          :ticker,
          :quantity,
          :credit_quantity,
          :debit_quantity,
          :balance_after,
          :history_description,
          :transaction_code
        ).map(&:to_s).join("\u001F")
      )

      "meroshare:#{mero_share_account.id}:transaction:#{fingerprint}"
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
      holdings = sure_account.holdings
        .where(account_provider_id: account_provider.id, cost_basis_locked: false, security_locked: false)

      holdings = holdings.where.not(external_id: imported_external_ids) if imported_external_ids.any?
      holdings.destroy_all
    end

    def complete_snapshot?(snapshot)
      ActiveModel::Type::Boolean.new.cast(snapshot["complete"])
    end
end

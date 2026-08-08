class UI::Account::ActivityDate < ApplicationComponent
  attr_reader :account, :data

  delegate :date, :entries, :balance, :transfers, to: :data

  def initialize(account:, data:)
    @account = account
    @data = data
  end

  def id
    dom_id(account, "entries_#{date}")
  end

  def broadcast_channel
    account
  end

  def end_balance_money
    balance&.end_balance_money || Money.new(0, account.currency)
  end

  # Legacy MeroShare imports were zero-value Transactions. Keep their old
  # rendering truthful until the next sync upgrades them to Trade records.
  def mero_share_quantity_history?
    return false unless entries.present? && entries.all? { |entry| entry.mero_share_transaction? && entry.amount.zero? }

    date < account.current_anchor_date
  end

  def broadcast_refresh!
    Turbo::StreamsChannel.broadcast_replace_to(
      broadcast_channel,
      target: id,
      renderable: self,
      layout: false
    )
  end
end

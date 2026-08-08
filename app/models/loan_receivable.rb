class LoanReceivable < ApplicationRecord
  include Accountable

  def transaction_driven_balance?
    true
  end

  class << self
    def color
      "#12B76A"
    end

    def icon
      "hand-coins"
    end

    def classification
      "asset"
    end

    def display_name
      "Money Lent"
    end
  end
end

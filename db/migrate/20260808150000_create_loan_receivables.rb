class CreateLoanReceivables < ActiveRecord::Migration[7.2]
  def change
    create_table :loan_receivables, id: :uuid do |t|
      t.jsonb :locked_attributes, default: {}
      t.string :subtype
      t.timestamps
    end
  end
end

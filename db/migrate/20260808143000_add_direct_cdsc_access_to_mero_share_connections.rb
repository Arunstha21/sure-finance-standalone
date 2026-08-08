# frozen_string_literal: true

class AddDirectCdscAccessToMeroShareConnections < ActiveRecord::Migration[7.2]
  def change
    change_table :mero_share_connections, bulk: true do |t|
      t.bigint :client_id
      t.string :dp_code
      t.string :dp_name
      t.text :username
      t.text :password
    end
  end
end

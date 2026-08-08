# frozen_string_literal: true

class AddUniqueDirectIdentityToMeroShareConnections < ActiveRecord::Migration[7.2]
  def change
    add_index :mero_share_connections,
              %i[family_id client_id username],
              unique: true,
              where: "client_id IS NOT NULL AND username IS NOT NULL",
              name: "idx_mero_share_connections_direct_identity"
  end
end

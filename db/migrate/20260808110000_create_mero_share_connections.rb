# frozen_string_literal: true

class CreateMeroShareConnections < ActiveRecord::Migration[7.2]
  def change
    create_table :mero_share_connections, id: :uuid do |t|
      t.references :family, null: false, type: :uuid, foreign_key: true
      t.references :user, null: false, type: :uuid, foreign_key: true
      t.string :name, null: false
      t.string :pairing_code_digest
      t.datetime :pairing_code_expires_at
      t.string :access_token_digest
      t.string :extension_name
      t.datetime :paired_at
      t.datetime :last_imported_at
      t.datetime :revoked_at
      t.timestamps
    end

    add_index :mero_share_connections,
              :pairing_code_digest,
              unique: true,
              where: "pairing_code_digest IS NOT NULL",
              name: "idx_mero_share_connections_pairing_code"
    add_index :mero_share_connections,
              :access_token_digest,
              unique: true,
              where: "access_token_digest IS NOT NULL",
              name: "idx_mero_share_connections_access_token"

    create_table :mero_share_accounts, id: :uuid do |t|
      t.references :mero_share_connection, null: false, type: :uuid, foreign_key: true
      t.string :boid, null: false
      t.string :name, null: false
      t.string :currency, null: false, default: "NPR"
      t.decimal :current_balance, precision: 19, scale: 4
      t.jsonb :raw_payload, default: {}
      t.datetime :last_imported_at
      t.timestamps
    end

    add_index :mero_share_accounts,
              [ :mero_share_connection_id, :boid ],
              unique: true,
              name: "idx_mero_share_accounts_connection_boid"
  end
end

class CreateRequests < ActiveRecord::Migration[6.1]
  def change
    enable_extension "pgcrypto"
    
    create_table :requests, id: :uuid do |t|
      t.string :idempotency_key, null: false
      t.string :status, null: false, default: "pending"
      t.string :request_type, null: false
      t.jsonb :payload, null: false, default: {}
      t.jsonb :result, default: {}
      t.string :error_message
      t.integer :attempt_count, null: false, default: 0
      t.integer :max_attempts, null: false, default: 3
      t.datetime :locked_at        # optimistic-lock: set when a worker picks it up
      t.string :locked_by          # worker/job ID that holds the lock
      t.datetime :completed_at
      t.datetime :cancelled_at
      t.timestamps
    end

    # Unique index guarantees exactly one row per idempotency key → DB-level duplicate guard
    add_index :requests, :idempotency_key, unique: true
    add_index :requests, :status
    add_index :requests, :created_at
    add_index :requests, :locked_at
  end
end
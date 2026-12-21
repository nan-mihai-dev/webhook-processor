class CreateParcels < ActiveRecord::Migration[8.1]
  def change
    create_table :parcels do |t|
      t.string :source, null: false
      t.string :tracking_number, null: false
      t.string :status, null: false
      t.datetime :last_event_at, null: false

      t.timestamps
    end

    add_index :parcels, [:source, :tracking_number], unique: true
  end
end

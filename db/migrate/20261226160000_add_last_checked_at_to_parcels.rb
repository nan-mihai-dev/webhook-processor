class AddLastCheckedAtToParcels < ActiveRecord::Migration[8.1]
  def change
    add_column :parcels, :last_checked_at, :datetime
  end
end

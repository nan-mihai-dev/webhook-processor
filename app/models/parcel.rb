# frozen_string_literal: true

class Parcel < ApplicationRecord
  validates :source, presence: true
  validates :last_event_at, presence: true
  validates :tracking_number, presence: true
  validates :status, presence: true

  # Listed in delivery order: status_position uses it to order events with the same time.
  enum :status, {
    created: 'created',
    in_transit: 'in_transit',
    delivered: 'delivered',
    failed: 'failed',
    returned: 'returned'
  }, default: :created

  def self.status_position(status)
    statuses.keys.index(status.to_s)
  end
end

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

  # Statuses after which the parcel is not expected to move again.
  FINISHED_STATUSES = %w[delivered failed returned].freeze

  # How long a parcel must go without an event before we ask the carrier about it,
  # and how long we then wait before asking again.
  QUIET_WINDOW = 6.hours

  scope :quiet, -> { where.not(status: FINISHED_STATUSES).where(last_event_at: ..QUIET_WINDOW.ago) }
  scope :trackable, -> { quiet.where(last_checked_at: [nil, ..QUIET_WINDOW.ago]) }

  def self.status_position(status)
    statuses.keys.index(status.to_s)
  end
end

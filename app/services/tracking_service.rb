# frozen_string_literal: true

# Applies a carrier tracking event to its parcel, whatever order events arrive in.
# Returns :created or :updated, or the reason the parcel was left unchanged:
#   :stale          - a later event was already applied
#   :repeated       - this exact event was already applied
#   :unknown_status - the carrier sent a status Parcel doesn't have
# Raises InvalidEvent for input that can never be applied, so callers know not to retry.
class TrackingService
  class InvalidEvent < StandardError; end

  def initialize(source:, tracking_number:, status:, occurred_at:)
    @source = source
    @tracking_number = tracking_number
    @status = status
    @occurred_at = occurred_at
  end

  def track
    raise InvalidEvent, 'no tracking number' if @tracking_number.blank?
    raise InvalidEvent, 'no status' if @status.blank?

    @occurred_at = parse_time(@occurred_at)

    unless Parcel.statuses.key?(@status)
      Rails.logger.warn "Unknown status #{@status.inspect} for parcel #{@source}/#{@tracking_number}, ignoring"
      return :unknown_status # retrying wouldn't help
    end

    parcel = find_parcel
    parcel ? update_parcel(parcel) : create_parcel
  end

  private

  def find_parcel
    Parcel.find_by(source: @source, tracking_number: @tracking_number)
  end

  def create_parcel
    Parcel.create!(source: @source, tracking_number: @tracking_number, status: @status, last_event_at: @occurred_at)
    :created
  rescue ActiveRecord::RecordNotUnique => e
    # A concurrent event created the parcel first, so apply this one as an update.
    update_parcel(find_parcel || raise(e))
  end

  def update_parcel(parcel)
    parcel.with_lock do # reloads the row, so the comparison uses the latest saved event
      reason = skip_reason(parcel)
      next reason if reason

      parcel.update!(last_event_at: @occurred_at, status: @status)
      :updated
    end
  end

  # nil when the event should be applied. Events with the same time are ordered by status,
  # so the result doesn't depend on arrival order.
  def skip_reason(parcel)
    event = [@occurred_at, Parcel.status_position(@status)]
    last_event = [parcel.last_event_at, Parcel.status_position(parcel.status)]

    case event <=> last_event
    when 0 then :repeated
    when -1 then :stale
    end
  end

  def parse_time(value)
    Time.iso8601(value.to_s)
  rescue ArgumentError
    raise InvalidEvent, "invalid occurred_at #{value.inspect}"
  end
end

class ProcessWebhookJob
  include Sidekiq::Job
  include WebhookProcessing

  sidekiq_options queue: :default, retry: 5, backtrace: true

  EVENT_HANDLERS = {
    'payment.succeeded' => :process_payment,
    'order.shipped' => :process_shipment,
    'test.event' => :process_test,
    'tracking.updated' => :process_tracking
  }.freeze

  private

  def process_payment(payload)
    Rails.logger.info "Payment processed: #{payload}"
  end

  def process_shipment(payload)
    Rails.logger.info "Shipment processed: #{payload}"
  end

  def process_tracking(payload)
    return fail_tracking(payload, 'no source') if webhook.source == 'unknown'

    result = TrackingService.new(
      source: webhook.source,
      tracking_number: payload['tracking_number'],
      status: payload['status'],
      occurred_at: payload['occurred_at']
    ).track
    log(:info, "Tracking #{result} for parcel #{webhook.source}/#{payload['tracking_number']}")
    report_unknown_status(payload) if result == :unknown_status
  rescue TrackingService::InvalidEvent => e # only bad input: anything else must raise so Sidekiq retries
    fail_tracking(payload, e.message)
  end

  # The fingerprint groups these into one Sentry issue per source and status, so a carrier
  # that starts sending a new status doesn't open an issue for every event.
  def report_unknown_status(payload)
    Sentry.capture_message(
      "Unknown tracking status #{payload['status'].inspect} from #{webhook.source}",
      level: :warning,
      fingerprint: ['tracking-unknown-status', webhook.source, payload['status'].to_s],
      contexts: { tracking: { webhook_id: webhook.id, tracking_number: payload['tracking_number'] } }
    )
  end

  # Marked failed without raising: a retry can't fix bad input.
  def fail_tracking(payload, reason)
    message = "Tracking webhook has #{reason}, parcel not updated"
    webhook.update!(status: :failed, last_error: message)
    Sentry.capture_message(
      message,
      level: :warning,
      contexts: { tracking: { webhook_id: webhook.id, tracking_number: payload['tracking_number'] } }
    )
  end

  def process_test(payload)
    sleep 2
    Rails.logger.info "Test webhook processed: #{payload['message']}"
  end
end

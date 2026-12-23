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
    return fail_unknown_source(payload) if webhook.source == 'unknown'

    result = TrackingService.new(
      source: webhook.source,
      tracking_number: payload.fetch('tracking_number'),
      status: payload.fetch('status'),
      occurred_at: payload.fetch('occurred_at')
    ).track
    log(:info, "Tracking #{result} for parcel #{webhook.source}/#{payload['tracking_number']}")
  end

  # Marked failed without raising: a retry can't supply the missing source.
  def fail_unknown_source(payload)
    message = 'Tracking webhook has no source, parcel not updated'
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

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

  # Saved in last_error. The replay rake task finds webhooks by this exact text.
  def self.tracking_error(reason)
    "Tracking webhook has #{reason}, parcel not updated"
  end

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
    fail_unknown_status(payload) if result == :unknown_status
  rescue TrackingService::InvalidEvent => e # only bad input: anything else must raise so Sidekiq retries
    fail_tracking(payload, e.message)
  end

  # Once the status is added to Parcel, `rake webhook:replay_unknown_status[status]` replays these.
  # The fingerprint groups them into one Sentry issue per source and status.
  def fail_unknown_status(payload)
    status = payload['status']
    fail_tracking(payload, "unknown status #{status}",
                  fingerprint: ['tracking-unknown-status', webhook.source, status.to_s])
  end

  # Marked failed without raising: a Sidekiq retry can't fix bad input or an unknown status.
  def fail_tracking(payload, reason, fingerprint: nil)
    message = self.class.tracking_error(reason)
    webhook.update!(status: :failed, last_error: message)
    Sentry.capture_message(
      "#{message} (source: #{webhook.source})",
      level: :warning,
      fingerprint: fingerprint,
      contexts: { tracking: { webhook_id: webhook.id, tracking_number: payload['tracking_number'] } }
    )
  end

  def process_test(payload)
    sleep 2
    Rails.logger.info "Test webhook processed: #{payload['message']}"
  end
end

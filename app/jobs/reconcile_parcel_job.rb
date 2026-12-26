# Asks the carrier where one parcel is and applies the answer, in case we missed a webhook.
#
#   429                                     runs again after the carrier's retry_after
#   404, bad data or an unknown status      reported to Sentry, not retried: it won't help
#   anything else (carrier down, DB error)  raises, so Sidekiq retries and Sentry hears of it
class ReconcileParcelJob
  include Sidekiq::Job

  DEFAULT_RETRY_AFTER = 60 # seconds, for a 429 that doesn't say how long to wait

  sidekiq_options queue: :low, retry: 5

  def perform(parcel_id)
    # Checked again: the parcel may have finished or been updated since it was enqueued.
    # Not `trackable`, which leaves out parcels ReconcileParcelsJob has just enqueued.
    @parcel = Parcel.quiet.find_by(id: parcel_id)
    return unless @parcel

    Sentry.set_context('parcel', @parcel.slice(:id, :source, :tracking_number))
    apply(CarrierClient.new.tracking(@parcel.tracking_number, source: @parcel.source))
  rescue CarrierClient::RateLimitError => e
    self.class.perform_in(e.retry_after || DEFAULT_RETRY_AFTER, parcel_id)
  rescue CarrierClient::ClientError => e
    raise unless e.status == 404

    report('not known to the carrier', 'not-found')
  rescue TrackingService::InvalidEvent => e
    report("carrier sent #{e.message}", 'bad-data')
  end

  private

  def apply(answer)
    raise TrackingService::InvalidEvent, 'an answer that is not a JSON object' unless answer.is_a?(Hash)

    status = answer['status']
    result = TrackingService.new(source: @parcel.source, tracking_number: @parcel.tracking_number,
                                 status: status, occurred_at: answer['occurred_at']).track
    Rails.logger.info "[ReconcileParcelJob] #{result} for parcel #{@parcel.source}/#{@parcel.tracking_number}"
    report("carrier sent unknown status #{status}", 'unknown-status', status.to_s) if result == :unknown_status
  end

  # The fingerprint groups reports into one Sentry issue per kind and source (and status).
  def report(reason, kind, *details)
    Sentry.capture_message(
      "Parcel not reconciled: #{reason} (source: #{@parcel.source})",
      level: :warning,
      fingerprint: ['reconcile-parcel', kind, @parcel.source, *details]
    )
  end
end

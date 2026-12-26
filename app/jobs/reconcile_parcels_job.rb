# Finds parcels whose webhooks may have been missed (see Parcel.trackable) and enqueues
# one ReconcileParcelJob for each, so a problem with one parcel doesn't affect the others.
#
# Runs hourly (config/schedule.yml, sidekiq-cron). It never calls the carrier itself.
class ReconcileParcelsJob
  include Sidekiq::Job

  # No retries: the next scheduled run picks up anything left over.
  sidekiq_options queue: :low, retry: false

  def perform
    ids = Parcel.trackable.ids
    ReconcileParcelJob.perform_bulk(ids.map { |id| [id] }) # pushed to Redis 1,000 at a time
    Rails.logger.info "[ReconcileParcelsJob] enqueued=#{ids.size}"
  end
end

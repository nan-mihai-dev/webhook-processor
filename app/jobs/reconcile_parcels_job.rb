# Finds parcels whose webhooks may have been missed (see Parcel.trackable) and enqueues
# one ReconcileParcelJob for each, so a problem with one parcel doesn't affect the others.
#
# Runs hourly (config/schedule.yml, sidekiq-cron). It never calls the carrier itself.
class ReconcileParcelsJob
  include Sidekiq::Job

  # No retries: the next scheduled run picks up anything left over.
  sidekiq_options queue: :low, retry: false

  def perform
    enqueued = 0

    Parcel.trackable.in_batches(of: 1_000) do |batch|
      ids = batch.ids
      ReconcileParcelJob.perform_bulk(ids.map { |id| [id] })
      # After the push: if it fails, the parcels stay trackable and the next run picks them up.
      Parcel.where(id: ids).update_all(last_checked_at: Time.current)
      enqueued += ids.size
    end

    Rails.logger.info "[ReconcileParcelsJob] enqueued=#{enqueued}"
  end
end

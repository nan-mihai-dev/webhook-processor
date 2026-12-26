require 'rails_helper'

RSpec.describe 'config/schedule.yml (sidekiq-cron)' do
  let(:schedule) { YAML.safe_load_file(Rails.root.join('config/schedule.yml')) }

  it 'runs StuckWebhookSweeperJob every 5 minutes on the default queue' do
    entry = schedule.fetch('stuck_webhook_sweeper')

    expect(entry).to include('cron' => '*/5 * * * *', 'class' => 'StuckWebhookSweeperJob', 'queue' => 'default')
    expect(StuckWebhookSweeperJob.get_sidekiq_options['queue'].to_s).to eq('default')
  end

  it 'runs ReconcileParcelsJob hourly on the low queue' do
    entry = schedule.fetch('reconcile_parcels')

    expect(entry).to include('cron' => '0 * * * *', 'class' => 'ReconcileParcelsJob', 'queue' => 'low')
  end

  it 'contains only valid sidekiq-cron jobs' do
    schedule.each do |name, entry|
      job = Sidekiq::Cron::Job.new(entry.merge('name' => name))
      expect(job).to be_valid, "#{name}: #{job.errors.join(', ')}"
    end
  end
end

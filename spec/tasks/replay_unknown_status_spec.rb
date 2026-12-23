require 'rails_helper'
require 'rake'

RSpec.describe 'rake webhook:replay_unknown_status' do
  before(:all) { Rails.application.load_tasks unless Rake::Task.task_defined?('webhook:replay_unknown_status') }

  let(:task) { Rake::Task['webhook:replay_unknown_status'] }

  # Run enqueued jobs straight away.
  before { allow(ProcessWebhookJob).to receive(:perform_async) { |id| ProcessWebhookJob.new.perform(id) } }
  after { task.reenable }

  # A webhook that failed before `status` was added to Parcel.
  def failed_webhook(tracking_number:, status:, occurred_at: '2026-12-21T10:00:00Z')
    create(:webhook, source: 'fedex', event_type: 'tracking.updated', status: :failed,
                     last_error: ProcessWebhookJob.tracking_error("unknown status #{status}"),
                     payload: { tracking_number: tracking_number, status: status, occurred_at: occurred_at }.to_json)
  end

  it 'replays only the webhooks that failed on that status' do
    replayed = failed_webhook(tracking_number: '1Z1', status: 'delivered')
    other_status = failed_webhook(tracking_number: '1Z2', status: 'customs_hold')
    other_error = create(:webhook, event_type: 'tracking.updated', status: :failed, last_error: 'RuntimeError: boom')

    expect { task.invoke('delivered') }.to output(/Replaying 1 webhook/).to_stdout

    expect(Parcel.sole).to have_attributes(tracking_number: '1Z1', status: 'delivered')
    expect(replayed.reload).to have_attributes(status: 'completed', last_error: nil)
    expect(other_status.reload).to be_failed
    expect(other_error.reload).to be_failed
  end

  it 'does not overwrite a parcel that has moved on since' do
    parcel = Parcel.create!(source: 'fedex', tracking_number: '1Z1', status: 'returned',
                            last_event_at: Time.iso8601('2026-12-21T12:00:00Z'))
    webhook = failed_webhook(tracking_number: '1Z1', status: 'delivered', occurred_at: '2026-12-21T10:00:00Z')

    expect { task.invoke('delivered') }.to output.to_stdout

    expect(parcel.reload.status).to eq('returned')
    expect(webhook.reload).to be_completed
  end

  it 'refuses a status that Parcel still does not have' do
    webhook = failed_webhook(tracking_number: '1Z1', status: 'customs_hold')

    expect { task.invoke('customs_hold') }.to raise_error(SystemExit).and output(/add it to Parcel/).to_stderr
    expect(webhook.reload).to be_failed
  end
end

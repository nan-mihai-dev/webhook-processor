require 'rails_helper'

RSpec.describe ReconcileParcelJob, type: :job do
  let(:client) { instance_double(CarrierClient) }
  let(:answer) { { 'tracking_number' => '1Z999', 'status' => 'delivered', 'occurred_at' => 1.hour.ago.iso8601 } }
  let!(:parcel) do
    Parcel.create!(source: 'fedex', tracking_number: '1Z999', status: 'in_transit', last_event_at: 1.day.ago)
  end

  before do
    allow(CarrierClient).to receive(:new).and_return(client)
    allow(client).to receive(:tracking).and_return(answer)
    allow(described_class).to receive(:perform_in)
    allow(Sentry).to receive(:capture_message)
  end

  def reconcile
    described_class.new.perform(parcel.id)
  end

  def expect_reported_without_retry(message, fingerprint)
    expect { reconcile }.not_to raise_error

    expect(Sentry).to have_received(:capture_message)
      .once.with(message, hash_including(level: :warning, fingerprint: fingerprint))
    expect(described_class).not_to have_received(:perform_in)
    expect(parcel.reload).to be_in_transit
  end

  it 'asks the carrier even though the parcel was marked as checked when it was enqueued' do
    parcel.update!(last_checked_at: Time.current)

    reconcile

    expect(client).to have_received(:tracking).once
  end

  it 'asks the carrier about the parcel and applies the answer' do
    reconcile

    expect(client).to have_received(:tracking).once.with('1Z999', source: 'fedex')
    expect(parcel.reload).to have_attributes(status: 'delivered', last_event_at: Time.iso8601(answer['occurred_at']))
    expect(Sentry).not_to have_received(:capture_message)
  end

  describe 'a parcel that changed after it was enqueued' do
    it 'does not ask the carrier when the parcel has finished' do
      parcel.update!(status: :delivered)

      reconcile

      expect(client).not_to have_received(:tracking)
    end

    it 'does not ask the carrier when a webhook has just updated the parcel' do
      parcel.update!(last_event_at: 1.minute.ago)

      reconcile

      expect(client).not_to have_received(:tracking)
    end

    it 'does nothing when the parcel was deleted' do
      parcel.destroy!

      expect { reconcile }.not_to raise_error
      expect(client).not_to have_received(:tracking)
    end

    it 'keeps the finished status when the parcel finishes while the carrier is answering' do
      allow(client).to receive(:tracking) do
        parcel.update!(status: :delivered, last_event_at: 1.minute.ago)
        answer.merge('status' => 'in_transit')
      end

      reconcile

      expect(parcel.reload).to be_delivered
    end
  end

  describe 'when the carrier rate limits (429)' do
    def rate_limit(retry_after)
      error = CarrierClient::RateLimitError.new('rate limited', status: 429, retry_after: retry_after)
      allow(client).to receive(:tracking).and_raise(error)
    end

    it 'runs again after retry_after' do
      rate_limit(30)

      expect { reconcile }.not_to raise_error

      expect(described_class).to have_received(:perform_in).once.with(30, parcel.id)
      expect(Sentry).not_to have_received(:capture_message)
    end

    it 'runs again after a default wait when the carrier gives no retry_after' do
      rate_limit(nil)

      reconcile

      expect(described_class).to have_received(:perform_in).once.with(described_class::DEFAULT_RETRY_AFTER, parcel.id)
    end
  end

  describe 'answers a retry cannot fix' do
    it 'reports a parcel the carrier does not know (404)' do
      allow(client).to receive(:tracking).and_raise(CarrierClient::ClientError.new('not found', status: 404))

      expect_reported_without_retry(/not known to the carrier.*fedex/, ['reconcile-parcel', 'not-found', 'fedex'])
    end

    it 'reports an invalid occurred_at' do
      answer['occurred_at'] = 'yesterday'

      expect_reported_without_retry(/invalid occurred_at "yesterday".*fedex/, ['reconcile-parcel', 'bad-data', 'fedex'])
    end

    it 'reports an answer that is not a JSON object' do
      allow(client).to receive(:tracking).and_return('<html>status page</html>')

      expect_reported_without_retry(/not a JSON object.*fedex/, ['reconcile-parcel', 'bad-data', 'fedex'])
    end

    it 'reports an unknown status' do
      answer['status'] = 'customs_hold'

      expect_reported_without_retry(/unknown status customs_hold.*fedex/,
                                    ['reconcile-parcel', 'unknown-status', 'fedex', 'customs_hold'])
    end
  end

  describe 'anything else' do
    it 'raises other 4xx errors, such as a rejected API key' do
      allow(client).to receive(:tracking).and_raise(CarrierClient::ClientError.new('forbidden', status: 403))

      expect { reconcile }.to raise_error(CarrierClient::ClientError)
    end

    it 'raises when the carrier is down' do
      allow(client).to receive(:tracking).and_raise(CarrierClient::ServerError.new('down', status: 503))

      expect { reconcile }.to raise_error(CarrierClient::ServerError)
    end

    it 'raises when the database fails' do
      allow_any_instance_of(TrackingService).to receive(:track).and_raise(ActiveRecord::ConnectionFailed)

      expect { reconcile }.to raise_error(ActiveRecord::ConnectionFailed)
    end
  end
end

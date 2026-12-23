require 'rails_helper'

RSpec.describe ProcessWebhookJob, type: :job do
  it_behaves_like 'a webhook processing job', event_type: 'order.shipped', handler: :process_shipment

  let(:webhook) { create(:webhook, event_type: 'test.event') }

  describe '#perform' do
    it 'marks webhook as processing' do
      described_class.new.perform(webhook.id)

      webhook.reload
      expect(webhook.processing? || webhook.completed?).to be true
    end

    it 'marks webhook as completed on success' do
      described_class.new.perform(webhook.id)

      webhook.reload
      expect(webhook.completed?).to be true
      expect(webhook.processed_at).to be_present
    end

    it 'sets processed_at timestamp' do

      described_class.new.perform(webhook.id)

      webhook.reload
      expect(webhook.processed_at).to be_present
    end

    context 'with payment.succeeded event' do
      let(:webhook) do
        create(:webhook,
               event_type: 'payment.succeeded',
               payload: '{"amount": 5000, "customer": "cus_123"}')
      end

      it 'processes successfully' do
        expect {
          described_class.new.perform(webhook.id)
        }.not_to raise_error

        webhook.reload
        expect(webhook.completed?).to be true
      end
    end

    context 'with order.shipped event' do
      let(:webhook) do
        create(:webhook,
               event_type: 'order.shipped',
               payload: '{"order_id": "ord_123"}')
      end

      it 'processes successfully' do
        expect {
          described_class.new.perform(webhook.id)
        }.not_to raise_error

        webhook.reload
        expect(webhook.completed?).to be true
      end
    end

    context 'with tracking.updated event' do
      let(:source) { 'fedex' }
      let(:payload) { { tracking_number: '1Z999', status: 'in_transit', occurred_at: '2026-12-21T10:00:00Z' } }
      let(:webhook) do
        create(:webhook,
               source: source,
               event_type: 'tracking.updated',
               payload: payload.to_json)
      end

      before { allow(Sentry).to receive(:capture_message) }

      it 'saves the tracking event to the parcel' do
        described_class.new.perform(webhook.id)

        expect(Parcel.sole).to have_attributes(
          source: 'fedex',
          tracking_number: '1Z999',
          status: 'in_transit',
          last_event_at: Time.iso8601('2026-12-21T10:00:00Z')
        )
        expect(webhook.reload).to be_completed
        expect(Sentry).not_to have_received(:capture_message)
      end

      it 'marks the webhook failed without raising when the tracking number is missing' do
        payload.delete(:tracking_number)

        expect { described_class.new.perform(webhook.id) }.not_to raise_error

        expect(webhook.reload).to be_failed
        expect(webhook.last_error).to match(/no tracking number/)
        expect(Parcel.count).to eq(0)
        expect(Sentry).to have_received(:capture_message).once
      end

      it 'marks the webhook failed without raising when the status is missing' do
        payload.delete(:status)

        expect { described_class.new.perform(webhook.id) }.not_to raise_error

        expect(webhook.reload).to be_failed
        expect(webhook.last_error).to match(/no status/)
        expect(Parcel.count).to eq(0)
        expect(Sentry).to have_received(:capture_message).once
      end

      it 'marks the webhook failed without raising when occurred_at is not ISO 8601' do
        payload[:occurred_at] = '21/12/2026 10:00'

        expect { described_class.new.perform(webhook.id) }.not_to raise_error

        expect(webhook.reload).to be_failed
        expect(webhook.last_error).to match(%r{invalid occurred_at "21/12/2026 10:00"})
        expect(Parcel.count).to eq(0)
        expect(Sentry).to have_received(:capture_message).once
      end

      it 'marks the webhook failed without raising when the status is unknown, so it can be replayed' do
        payload[:status] = 'customs_hold'

        expect { described_class.new.perform(webhook.id) }.not_to raise_error

        expect(webhook.reload).to be_failed
        expect(webhook.last_error).to eq('Tracking webhook has unknown status customs_hold, parcel not updated')
        expect(Parcel.count).to eq(0)
        expect(Sentry).to have_received(:capture_message).once.with(/unknown status customs_hold.*\(source: fedex\)/, anything)
      end

      it 'groups unknown-status alerts in Sentry by source and status' do
        fingerprints = []
        allow(Sentry).to receive(:capture_message) { |_message, **options| fingerprints << options[:fingerprint] }

        [%w[fedex 1Z1 customs_hold], %w[fedex 1Z2 customs_hold], %w[fedex 1Z3 lost], %w[ups 1Z4 customs_hold]]
          .each do |source, tracking_number, status|
            event = create(:webhook, source: source, event_type: 'tracking.updated',
                                     payload: payload.merge(tracking_number: tracking_number, status: status).to_json)
            described_class.new.perform(event.id)
          end

        expect(fingerprints).to eq([
          %w[tracking-unknown-status fedex customs_hold],
          %w[tracking-unknown-status fedex customs_hold], # another parcel, same Sentry issue
          %w[tracking-unknown-status fedex lost],
          %w[tracking-unknown-status ups customs_hold]
        ])
      end

      it 'does not alert for a stale or repeated event' do
        2.times { described_class.new.perform(create(:webhook, webhook.attributes.slice('source', 'event_type', 'payload')).id) }
        payload[:occurred_at] = '2026-12-21T08:00:00Z'
        described_class.new.perform(create(:webhook, source: source, event_type: 'tracking.updated', payload: payload.to_json).id)

        expect(Sentry).not_to have_received(:capture_message)
      end

      context 'when the source is unknown' do
        let(:source) { 'unknown' }

        it 'reports to Sentry and marks the webhook failed without raising or calling TrackingService' do
          allow(TrackingService).to receive(:new).and_call_original

          expect { described_class.new.perform(webhook.id) }.not_to raise_error # raising would make Sidekiq retry

          expect(webhook.reload).to be_failed
          expect(webhook.last_error).to match(/no source/)
          expect(TrackingService).not_to have_received(:new)
          expect(Sentry).to have_received(:capture_message).once.with(
            /no source/,
            hash_including(contexts: { tracking: { webhook_id: webhook.id, tracking_number: '1Z999' } })
          )
        end
      end
    end

    context 'when webhook not found' do
      it 'skips silently without raising' do
        expect {
          described_class.new.perform(99999)
        }.not_to raise_error
      end
    end

    context 'when processing fails' do
      it 'marks webhook as failed' do
        # Make the job fail by causing an error
        allow_any_instance_of(ProcessWebhookJob).to receive(:process_test).and_raise(StandardError)

        begin
          described_class.new.perform(webhook.id)
        rescue StandardError
          # Expected to raise
        end

        webhook.reload
        expect(webhook.failed?).to be true
      end
    end
  end
end
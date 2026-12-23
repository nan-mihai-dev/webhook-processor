require 'rails_helper'

RSpec.describe TrackingService do
  let(:source) { 'fedex' }
  let(:tracking_number) { '1Z999' }

  def track(status:, occurred_at:)
    described_class.new(
      source: source, tracking_number: tracking_number, status: status, occurred_at: occurred_at
    ).track
  end

  describe '#track' do
    it 'creates the parcel and returns :created when it is new' do
      result = nil

      expect { result = track(status: 'created', occurred_at: '2026-12-21T10:00:00Z') }
        .to change(Parcel, :count).by(1)

      expect(result).to eq(:created)
      expect(Parcel.last).to have_attributes(
        source: source,
        tracking_number: tracking_number,
        status: 'created',
        last_event_at: Time.iso8601('2026-12-21T10:00:00Z')
      )
    end

    context 'when the parcel already exists' do
      let!(:parcel) do
        Parcel.create!(
          source: source,
          tracking_number: tracking_number,
          status: 'in_transit',
          last_event_at: Time.iso8601('2026-12-21T10:00:00Z')
        )
      end

      it 'updates the status and time and returns :updated for a newer event' do
        expect(track(status: 'delivered', occurred_at: '2026-12-21T12:00:00Z')).to eq(:updated)

        expect(parcel.reload).to have_attributes(
          status: 'delivered',
          last_event_at: Time.iso8601('2026-12-21T12:00:00Z')
        )
      end

      it 'changes nothing and returns :stale for an older event' do
        result = nil

        expect { result = track(status: 'created', occurred_at: '2026-12-21T08:00:00Z') }
          .not_to(change { parcel.reload.attributes })

        expect(result).to eq(:stale)
      end

      it 'updates when an event with the same time has a later status' do
        expect(track(status: 'delivered', occurred_at: '2026-12-21T10:00:00Z')).to eq(:updated)
        expect(parcel.reload.status).to eq('delivered')
      end

      it 'returns :stale for an event with the same time and an earlier status' do
        expect(track(status: 'created', occurred_at: '2026-12-21T10:00:00Z')).to eq(:stale)
        expect(parcel.reload.status).to eq('in_transit')
      end

      it 'returns :repeated for a repeat of the same event' do
        expect(track(status: 'in_transit', occurred_at: '2026-12-21T10:00:00Z')).to eq(:repeated)
      end

      it 'logs and returns :unknown_status for a status it does not know' do
        allow(Rails.logger).to receive(:warn)

        expect(track(status: 'teleported', occurred_at: '2026-12-21T12:00:00Z')).to eq(:unknown_status)
        expect(parcel.reload.status).to eq('in_transit')
        expect(Rails.logger).to have_received(:warn).with(/unknown status "teleported"/i)
      end
    end

    context 'when a concurrent event creates the parcel first' do
      # The first lookup finds nothing, but by the time we insert, the other event's row exists.
      before do
        Parcel.create!(source: source, tracking_number: tracking_number, status: 'created',
                       last_event_at: Time.iso8601('2026-12-21T10:00:00Z'))
        lookups = 0
        allow(Parcel).to receive(:find_by).and_wrap_original do |original, *args, **kwargs|
          (lookups += 1) == 1 ? nil : original.call(*args, **kwargs)
        end
      end

      it 'applies a newer event as an update' do
        expect(track(status: 'in_transit', occurred_at: '2026-12-21T12:00:00Z')).to eq(:updated)
        expect(Parcel.sole.status).to eq('in_transit')
      end

      it 'returns :stale for an older event' do
        expect(track(status: 'in_transit', occurred_at: '2026-12-21T08:00:00Z')).to eq(:stale)
        expect(Parcel.sole.status).to eq('created')
      end
    end
  end
end

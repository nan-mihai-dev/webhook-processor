require 'rails_helper'

RSpec.describe ReconcileParcelsJob, type: :job do
  def create_parcel(tracking_number, status: 'in_transit', last_event_at: 1.day.ago)
    Parcel.create!(source: 'fedex', tracking_number: tracking_number, status: status, last_event_at: last_event_at)
  end

  before { allow(ReconcileParcelJob).to receive(:perform_bulk) }

  it 'enqueues one job per trackable parcel' do
    first = create_parcel('1Z-1')
    second = create_parcel('1Z-2')
    create_parcel('1Z-delivered', status: 'delivered')
    create_parcel('1Z-recent', last_event_at: 1.minute.ago)

    described_class.new.perform

    expect(ReconcileParcelJob).to have_received(:perform_bulk).once.with(contain_exactly([first.id], [second.id]))
  end

  it 'waits 6 hours before enqueueing the same parcel again' do
    parcel = create_parcel('1Z-1')

    described_class.new.perform
    travel_to(5.hours.from_now) { described_class.new.perform }
    expect(ReconcileParcelJob).to have_received(:perform_bulk).once

    travel_to(6.hours.from_now + 1.second) { described_class.new.perform }
    expect(ReconcileParcelJob).to have_received(:perform_bulk).with([[parcel.id]]).twice
  end

  it 'does not mark parcels as checked when enqueueing fails, so the next run picks them up' do
    parcel = create_parcel('1Z-1')
    allow(ReconcileParcelJob).to receive(:perform_bulk).and_raise(RedisClient::CannotConnectError)

    expect { described_class.new.perform }.to raise_error(RedisClient::CannotConnectError)

    expect(Parcel.trackable).to contain_exactly(parcel)
  end
end

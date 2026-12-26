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
end

require 'rails_helper'

RSpec.describe Parcel, type: :model do
  def create_parcel(tracking_number, status: 'in_transit', last_event_at: 1.day.ago, last_checked_at: nil)
    described_class.create!(source: 'fedex', tracking_number: tracking_number, status: status,
                            last_event_at: last_event_at, last_checked_at: last_checked_at)
  end

  describe '.quiet' do
    it 'returns only parcels that can still move' do
      parcels = described_class.statuses.keys.to_h { |status| [status, create_parcel("1Z-#{status}", status: status)] }

      expect(described_class.quiet).to contain_exactly(parcels['created'], parcels['in_transit'])
    end

    it 'returns only parcels with no event in the last 6 hours' do
      freeze_time do
        create_parcel('1Z-recent', last_event_at: 6.hours.ago + 1.second)
        quiet = create_parcel('1Z-quiet', last_event_at: 6.hours.ago)

        expect(described_class.quiet).to contain_exactly(quiet)
      end
    end
  end

  describe '.trackable' do
    it 'returns quiet parcels that were never checked or not in the last 6 hours' do
      freeze_time do
        never_checked = create_parcel('1Z-never')
        checked_before = create_parcel('1Z-before', last_checked_at: 6.hours.ago)
        create_parcel('1Z-just-checked', last_checked_at: 6.hours.ago + 1.second)
        create_parcel('1Z-delivered', status: 'delivered')
        create_parcel('1Z-recent', last_event_at: 1.minute.ago)

        expect(described_class.trackable).to contain_exactly(never_checked, checked_before)
      end
    end
  end
end

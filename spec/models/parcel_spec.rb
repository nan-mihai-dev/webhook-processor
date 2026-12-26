require 'rails_helper'

RSpec.describe Parcel, type: :model do
  describe '.trackable' do
    it 'returns only parcels that can still move' do
      parcels = described_class.statuses.keys.to_h do |status|
        [status, described_class.create!(source: 'fedex', tracking_number: "1Z-#{status}", status: status,
                                         last_event_at: Time.current)]
      end

      expect(described_class.trackable).to contain_exactly(parcels['created'], parcels['in_transit'])
    end
  end
end

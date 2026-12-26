require 'rails_helper'

RSpec.describe CarrierClient do
  subject(:client) { described_class.new(base_url: base_url) }

  let(:base_url) { 'https://carrier.test' }
  let(:labels_url) { "#{base_url}/labels" }
  let(:shipment) { { 'order_id' => 'ord_123', 'service' => 'ground' } }
  let(:idempotency_key) { 'webhook-42-label' }
  let(:label_response) do
    {
      status: 201,
      body: { id: 'lbl_1', tracking_number: '1Z999' }.to_json,
      headers: { 'Content-Type' => 'application/json' }
    }
  end
  # Seconds the retry middleware waited between attempts (stubbed so specs don't sleep).
  let(:sleeps) { [] }

  before do
    allow_any_instance_of(Faraday::Retry::Middleware).to receive(:sleep) { |_middleware, seconds| sleeps << seconds }
  end

  def create_label
    client.create_label(shipment, idempotency_key: idempotency_key)
  end

  describe '#create_label' do
    it 'returns the parsed label and sends the shipment as JSON with the idempotency key' do
      stub_request(:post, labels_url).to_return(label_response)

      expect(create_label).to eq('id' => 'lbl_1', 'tracking_number' => '1Z999')
      expect(
        a_request(:post, labels_url).with(body: shipment.to_json, headers: { 'Idempotency-Key' => idempotency_key })
      ).to have_been_made.once
    end

    it 'requires an idempotency key, since failed calls are retried' do
      expect { client.create_label(shipment, idempotency_key: ' ') }.to raise_error(ArgumentError, /idempotency_key/)
    end

    context 'when the carrier times out' do
      it 'raises CarrierClient::TimeoutError when the connection times out on every attempt' do
        stub_request(:post, labels_url).to_timeout

        expect { create_label }.to raise_error(CarrierClient::TimeoutError)
        expect(a_request(:post, labels_url)).to have_been_made.times(3)
      end

      it 'raises CarrierClient::TimeoutError when reading the response times out on every attempt' do
        stub_request(:post, labels_url).to_raise(Net::ReadTimeout)

        expect { create_label }.to raise_error(CarrierClient::TimeoutError)
        expect(a_request(:post, labels_url)).to have_been_made.times(3)
      end

      it 'retries and succeeds when a later attempt gets through' do
        stub_request(:post, labels_url).to_timeout.then.to_return(label_response)

        expect(create_label).to include('id' => 'lbl_1')
        expect(a_request(:post, labels_url).with(headers: { 'Idempotency-Key' => idempotency_key }))
          .to have_been_made.twice
      end
    end

    context 'when the carrier cannot be reached' do
      it 'raises CarrierClient::ConnectionError, not a timeout, when the connection is refused' do
        stub_request(:post, labels_url).to_raise(Errno::ECONNREFUSED)

        expect { create_label }.to raise_error(CarrierClient::ConnectionError) do |e|
          expect(e).not_to be_a(CarrierClient::TimeoutError)
          expect(e.message).to match(/Connection refused/).and(satisfy { |m| !m.include?('timed out') })
        end
        expect(a_request(:post, labels_url)).to have_been_made.times(3) # never sent, so safe to retry
      end

      it 'raises CarrierClient::ConnectionError when the carrier host does not resolve' do
        stub_request(:post, labels_url).to_raise(SocketError.new('getaddrinfo: Name or service not known'))

        expect { create_label }.to raise_error(CarrierClient::ConnectionError, /Name or service not known/)
      end
    end

    context 'when the carrier returns a 5xx' do
      it 'retries with backoff and returns the label once the carrier recovers' do
        stub_request(:post, labels_url).to_return({ status: 503 }, { status: 502 }).then.to_return(label_response)

        expect(create_label).to include('id' => 'lbl_1')
        expect(a_request(:post, labels_url)).to have_been_made.times(3)
        expect(sleeps.size).to eq(2)
        expect(sleeps.last).to be > sleeps.first # exponential backoff
      end

      it 'logs each retry with the status that caused it' do
        allow(Rails.logger).to receive(:warn)
        stub_request(:post, labels_url).to_return({ status: 503 }, { status: 502 }).then.to_return(label_response)

        create_label

        expect(Rails.logger).to have_received(:warn).with(%r{POST /labels failed \(HTTP 503\), retry 1/2})
        expect(Rails.logger).to have_received(:warn).with(%r{POST /labels failed \(HTTP 502\), retry 2/2})
      end

      it 'raises CarrierClient::ServerError with the status once retries are exhausted' do
        stub_request(:post, labels_url).to_return(status: 500, body: 'boom')

        expect { create_label }.to raise_error(CarrierClient::ServerError) { |e| expect(e.status).to eq(500) }
        expect(a_request(:post, labels_url)).to have_been_made.times(3)
      end
    end

    context 'when the carrier rate limits (429)' do
      it 'waits for Retry-After and retries' do
        stub_request(:post, labels_url).to_return(status: 429, headers: { 'Retry-After' => '2' })
          .then.to_return(label_response)

        expect(create_label).to include('id' => 'lbl_1')
        expect(sleeps).to eq([2.0])
      end

      it 'raises CarrierClient::RateLimitError without waiting when Retry-After is too long to block on' do
        stub_request(:post, labels_url).to_return(status: 429, headers: { 'Retry-After' => '30' })

        expect { create_label }.to raise_error(CarrierClient::RateLimitError) do |e|
          expect(e.retry_after).to eq(30)
          expect(e).not_to be_a(CarrierClient::ClientError) # rescuing ClientError means "don't retry"
        end
        expect(a_request(:post, labels_url)).to have_been_made.once
        expect(sleeps).to be_empty
      end

      it 'raises CarrierClient::RateLimitError once retries are exhausted' do
        stub_request(:post, labels_url).to_return(status: 429, headers: { 'Retry-After' => '1' })

        expect { create_label }.to raise_error(CarrierClient::RateLimitError) { |e| expect(e.retry_after).to eq(1) }
        expect(a_request(:post, labels_url)).to have_been_made.times(3)
      end
    end

    context 'when the carrier rejects the request (4xx)' do
      it 'raises CarrierClient::ClientError without retrying' do
        stub_request(:post, labels_url).to_return(
          status: 422, body: { error: 'invalid address' }.to_json, headers: { 'Content-Type' => 'application/json' }
        )

        expect { create_label }.to raise_error(CarrierClient::ClientError, /422/) { |e| expect(e.status).to eq(422) }
        expect(a_request(:post, labels_url)).to have_been_made.once
      end
    end

    it 'wraps any other Faraday failure in CarrierClient::Error' do
      stub_request(:post, labels_url).to_return(status: 201, body: 'not json', headers: { 'Content-Type' => 'application/json' })

      expect { create_label }.to raise_error(CarrierClient::Error) { |e| expect(e.cause).to be_a(Faraday::ParsingError) }
    end
  end

  describe '#tracking' do
    let(:tracking_url) { "#{base_url}/tracking/1Z999" }
    let(:tracking_response) do
      {
        status: 200,
        body: { tracking_number: '1Z999', status: 'in_transit', occurred_at: '2026-12-26T10:00:00Z' }.to_json,
        headers: { 'Content-Type' => 'application/json' }
      }
    end

    def tracking
      client.tracking('1Z999', source: 'fedex')
    end

    def stub_tracking
      stub_request(:get, tracking_url).with(query: { source: 'fedex' })
    end

    it 'returns the parsed tracking details for the parcel and its source' do
      request = stub_tracking.to_return(tracking_response)

      expect(tracking).to eq(
        'tracking_number' => '1Z999', 'status' => 'in_transit', 'occurred_at' => '2026-12-26T10:00:00Z'
      )
      expect(request).to have_been_made.once
    end

    it 'escapes the tracking number, so it cannot change the requested path' do
      request = stub_request(:get, "#{base_url}/tracking/1Z%2F9%3F9").with(query: { source: 'fedex' })
                                                                   .to_return(tracking_response)

      client.tracking('1Z/9?9', source: 'fedex')

      expect(request).to have_been_made.once
    end

    it 'requires a tracking number and a source' do
      expect { client.tracking(' ', source: 'fedex') }.to raise_error(ArgumentError, /tracking_number/)
      expect { client.tracking('1Z999', source: nil) }.to raise_error(ArgumentError, /source/)
    end

    it 'retries and succeeds when a later attempt gets through' do
      request = stub_tracking.to_timeout.then.to_return({ status: 503 }, tracking_response)

      expect(tracking).to include('status' => 'in_transit')
      expect(request).to have_been_made.times(3)
    end

    it 'raises CarrierClient::TimeoutError when every attempt times out' do
      request = stub_tracking.to_raise(Net::ReadTimeout)

      expect { tracking }.to raise_error(CarrierClient::TimeoutError)
      expect(request).to have_been_made.times(3)
    end

    it 'raises CarrierClient::ConnectionError when the connection is refused' do
      stub_tracking.to_raise(Errno::ECONNREFUSED)

      expect { tracking }.to raise_error(CarrierClient::ConnectionError)
    end

    it 'raises CarrierClient::ServerError once retries are exhausted' do
      request = stub_tracking.to_return(status: 500)

      expect { tracking }.to raise_error(CarrierClient::ServerError) { |e| expect(e.status).to eq(500) }
      expect(request).to have_been_made.times(3)
    end

    it 'raises CarrierClient::RateLimitError with the wait when Retry-After is too long to block on' do
      request = stub_tracking.to_return(status: 429, headers: { 'Retry-After' => '30' })

      expect { tracking }.to raise_error(CarrierClient::RateLimitError) { |e| expect(e.retry_after).to eq(30) }
      expect(request).to have_been_made.once
    end

    it 'raises CarrierClient::ClientError without retrying when the carrier does not know the parcel' do
      request = stub_tracking.to_return(status: 404)

      expect { tracking }.to raise_error(CarrierClient::ClientError) { |e| expect(e.status).to eq(404) }
      expect(request).to have_been_made.once
    end
  end
end

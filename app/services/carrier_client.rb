# HTTP client for the shipping carrier's API.
#
# Every failure is raised as a CarrierClient::Error subclass, so callers (e.g. a
# Sidekiq job, which retries on raise) never handle Faraday's exceptions directly:
#   TimeoutError     connect/read timeout                retried here, then raised
#   ConnectionError  refused, DNS failure, reset         retried here, then raised
#   ServerError      5xx                                 retried here, then raised
#   RateLimitError   429; #retry_after (seconds, or nil) retried here, then raised
#   ClientError      other 4xx (bad request)             never retried: resending won't help
#
# Retries: up to MAX_RETRIES with exponential backoff and jitter. A Retry-After header
# is honored up to MAX_RETRY_WAIT; a longer one raises RateLimitError straight away, so
# the caller can reschedule instead of holding a Sidekiq thread.
#
# Timeouts: OPEN_TIMEOUT bounds connecting (TCP + TLS), READ_TIMEOUT bounds each wait
# for response data. A timed-out POST may still have been processed by the carrier,
# which is why POSTs are retried only with an Idempotency-Key: the carrier returns the
# original result for a repeated key instead of creating a second label. Callers pass a
# key that is stable across Sidekiq retries too (e.g. derived from the webhook id).
#
# Assumption: retrying POSTs is safe only if the carrier honors Idempotency-Key. For a
# carrier that doesn't, remove :post from RETRY_OPTIONS[:methods] and, before creating,
# look the label up by your own reference (e.g. the order id) so a retried job finds the
# label an earlier attempt created instead of making a second one.
#
# Trade-off: the caller's thread is blocked for the whole call. Worst case is about 23s
# (3 attempts x 7s of timeouts, plus ~2s of backoff), or about 31s if slow responses also
# carry a 5s Retry-After. READ_TIMEOUT applies to each read, so a carrier that trickles
# bytes can stretch an attempt further. Bounded, but it counts against Sidekiq concurrency.
class CarrierClient
  class Error < StandardError; end
  class TimeoutError < Error; end
  class ConnectionError < Error; end

  # An error response from the carrier (after any retries).
  class ResponseError < Error
    attr_reader :status

    def initialize(message, status:)
      super(message)
      @status = status
    end
  end

  class ClientError < ResponseError; end
  class ServerError < ResponseError; end

  # Not a ClientError: rescuing ClientError means "don't retry", but a 429 should be retried later.
  class RateLimitError < ResponseError
    attr_reader :retry_after

    def initialize(message, status:, retry_after:)
      super(message, status: status)
      @retry_after = retry_after
    end
  end

  DEFAULT_BASE_URL = 'https://api.carrier.example'.freeze
  OPEN_TIMEOUT = 2 # seconds
  READ_TIMEOUT = 5 # seconds
  MAX_RETRIES = 2
  MAX_RETRY_WAIT = 5 # seconds
  RETRY_STATUSES = [429, 500, 502, 503, 504].freeze

  RETRY_OPTIONS = {
    max: MAX_RETRIES,
    interval: 0.5,
    backoff_factor: 2,
    interval_randomness: 0.5,
    max_interval: MAX_RETRY_WAIT,
    retry_statuses: RETRY_STATUSES,
    # Open timeouts surface as ConnectionFailed, which isn't retried by default.
    exceptions: Faraday::Retry::Middleware::DEFAULT_EXCEPTIONS + [Faraday::ConnectionFailed],
    # POST is safe to retry only because every POST carries an Idempotency-Key.
    methods: Faraday::Retry::Middleware::IDEMPOTENT_METHODS + [:post],
    retry_block: lambda do |env:, retry_count:, exception:, will_retry_in:, **|
      reason = exception.is_a?(Faraday::RetriableResponse) ? "HTTP #{exception.response_status}" : exception.class.name
      Rails.logger.warn "[CarrierClient] #{env.method.upcase} #{env.url.path} failed (#{reason}), " \
                        "retry #{retry_count + 1}/#{MAX_RETRIES} in #{will_retry_in.round(2)}s"
    end
  }.freeze

  def initialize(base_url: ENV.fetch('CARRIER_API_URL', DEFAULT_BASE_URL))
    @connection = Faraday.new(
      url: base_url,
      request: { open_timeout: OPEN_TIMEOUT, read_timeout: READ_TIMEOUT }
    ) do |f|
      f.request :json
      f.response :raise_error # outside :retry, so it sees only the final response
      f.request :retry, RETRY_OPTIONS
      f.response :json
    end
  end

  def create_label(shipment, idempotency_key:)
    post('/labels', shipment, idempotency_key: idempotency_key)
  end

  # The source says which carrier the number belongs to: numbers are unique only per source.
  def tracking(tracking_number, source:)
    raise ArgumentError, 'tracking_number is required' if tracking_number.blank?
    raise ArgumentError, 'source is required' if source.blank?

    get("/tracking/#{ERB::Util.url_encode(tracking_number)}", source: source)
  end

  private

  def post(path, body, idempotency_key:)
    raise ArgumentError, 'idempotency_key is required' if idempotency_key.blank?

    translate_errors(path) { @connection.post(path, body, 'Idempotency-Key' => idempotency_key).body }
  end

  # No Idempotency-Key: a GET changes nothing at the carrier, so repeating it is safe.
  def get(path, params)
    translate_errors(path) { @connection.get(path, params).body }
  end

  # Runs the request and re-raises Faraday's errors as CarrierClient errors.
  # Faraday::TimeoutError is a Faraday::ServerError, so it must be rescued first.
  # The original Faraday error is kept as #cause.
  def translate_errors(path)
    yield
  rescue Faraday::TimeoutError => e
    raise TimeoutError, "Carrier request to #{path} timed out waiting for a response: #{e.message}"
  rescue Faraday::ConnectionFailed => e
    # Net::HTTP's open timeout also arrives as ConnectionFailed. Anything else
    # (refused, DNS failure, reset) is a connection problem, not slowness.
    if e.wrapped_exception.is_a?(Net::OpenTimeout)
      raise TimeoutError, "Carrier request to #{path} timed out connecting: #{e.message}"
    end
    raise ConnectionError, "Could not connect to the carrier for #{path}: #{e.message}"
  rescue Faraday::TooManyRequestsError => e
    raise RateLimitError.new("Carrier rate limited #{path} (HTTP 429)",
                             status: 429, retry_after: retry_after_seconds(e.response_headers))
  rescue Faraday::ClientError => e
    raise ClientError.new("Carrier rejected #{path} (HTTP #{e.response_status}): #{e.response_body}",
                          status: e.response_status)
  rescue Faraday::ServerError => e
    raise ServerError.new("Carrier failed on #{path} (HTTP #{e.response_status})", status: e.response_status)
  rescue Faraday::Error => e
    raise Error, "Carrier request to #{path} failed: #{e.class}: #{e.message}"
  end

  # Retry-After is either delay-seconds or an HTTP date (RFC 9110).
  def retry_after_seconds(headers)
    value = headers&.[]('Retry-After')
    return if value.blank?

    Integer(value, exception: false) || [(Time.httpdate(value) - Time.current).ceil, 0].max
  rescue ArgumentError
    nil
  end
end

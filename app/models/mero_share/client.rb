# frozen_string_literal: true

module MeroShare
  # Read-only client for the CDSC MeroShare endpoints used by the web app.
  #
  # The authorization value returned by CDSC is kept only on this instance. It
  # is never returned to the controller, persisted, or included in logs.
  class Client
    extend SslConfigurable

    class Error < StandardError; end
    class ConfigurationError < Error; end
    class AuthenticationError < Error; end
    class ProviderUnavailable < Error; end
    class InvalidResponse < Error; end

    BASE_URL = "https://webbackend.cdsc.com.np"
    CAPITALS_PATH = "/api/meroShare/capital/"
    AUTH_PATH = "/api/meroShare/auth/"
    OWN_DETAIL_PATH = "/api/meroShare/ownDetail/"
    PORTFOLIO_PATH = "/api/meroShareView/myPortfolio/"
    WACC_PATH = "/api/myPurchase/waccReport/"

    HTTP_TIMEOUT = 20
    HTTP_OPEN_TIMEOUT = 5
    MAX_PROFILE_BYTES = 256.kilobytes
    MAX_CAPITALS_BYTES = 1.megabyte
    MAX_PORTFOLIO_BYTES = 5.megabytes
    MAX_WACC_BYTES = 5.megabytes
    MAX_HOLDINGS = MeroShareAccount::Importer::MAX_HOLDINGS_PER_ACCOUNT
    PAGE_SIZE = 200
    CAPITALS_CACHE_KEY = "mero_share/capitals/v1"

    class << self
      def capitals
        Rails.cache.fetch(CAPITALS_CACHE_KEY, expires_in: 12.hours) do
          new.capitals
        end
      end
    end

    def initialize(client_id: nil, username: nil, password: nil, client: nil, clock: -> { Time.current })
      @client_id = client_id
      @username = username
      @password = password
      @client = client || build_client
      @clock = clock
    end

    def capitals
      payload = get_json(CAPITALS_PATH, authenticated: false, max_bytes: MAX_CAPITALS_BYTES)
      raise InvalidResponse, "MeroShare returned an invalid DP list" unless payload.is_a?(Array)

      payload.filter_map do |raw_capital|
        next unless raw_capital.is_a?(Hash)

        capital = raw_capital.stringify_keys
        id = integer_value(capital["id"])
        code = capital["code"].to_s.strip
        name = capital["name"].to_s.strip
        next if id.blank? || id <= 0 || code.blank? || name.blank?

        { "id" => id, "code" => code, "name" => name }
      end.sort_by { |capital| [ capital.fetch("name"), capital.fetch("code") ] }
    end

    def portfolio_snapshot
      validate_credentials!
      authenticate!

      detail = own_detail
      demat = normalized_demat(detail["demat"])
      client_code = detail["clientCode"].to_s.strip
      raise InvalidResponse, "MeroShare profile did not include a client code" if client_code.blank?

      portfolio = portfolio(demat:, client_code:)
      wacc = wacc_report(demat:)
      build_snapshot(detail:, demat:, portfolio:, wacc:)
    end

    private
      attr_reader :client, :client_id, :username, :password, :clock

      def authenticate!
        response = perform_request(
          :post,
          AUTH_PATH,
          body: {
            "clientId" => integer_value(client_id),
            "username" => username.to_s,
            "password" => password.to_s
          },
          authenticated: false,
          max_bytes: MAX_PROFILE_BYTES,
          authentication_request: true
        )

        @authorization = response.headers["authorization"].to_s.strip
        raise InvalidResponse, "MeroShare authentication response did not include authorization" if @authorization.blank?
      end

      def own_detail
        payload = get_json(OWN_DETAIL_PATH, max_bytes: MAX_PROFILE_BYTES)
        detail = if payload.is_a?(Array)
          payload.first
        elsif payload.is_a?(Hash)
          payload["ownDetail"] || payload["data"] || payload
        end
        detail = detail.first if detail.is_a?(Array)

        raise InvalidResponse, "MeroShare returned invalid user details" unless detail.is_a?(Hash)

        detail.stringify_keys
      end

      def portfolio(demat:, client_code:)
        rows = []
        first_page = nil
        page = 1

        loop do
          payload = post_json(
            PORTFOLIO_PATH,
            {
              "sortBy" => "script",
              "demat" => [ demat ],
              "clientCode" => client_code,
              "page" => page,
              "size" => PAGE_SIZE,
              "sortAsc" => true
            },
            max_bytes: MAX_PORTFOLIO_BYTES
          )
          raise InvalidResponse, "MeroShare returned invalid portfolio data" unless payload.is_a?(Hash)

          first_page ||= payload
          page_rows = payload["meroShareMyPortfolio"]
          raise InvalidResponse, "MeroShare portfolio did not include holdings" unless page_rows.is_a?(Array)

          rows.concat(page_rows)
          total_items = integer_value(payload["totalItems"]) || rows.length
          raise InvalidResponse, "MeroShare returned an invalid holdings count" if total_items.negative?
          raise InvalidResponse, "MeroShare portfolio exceeds #{MAX_HOLDINGS} holdings" if total_items > MAX_HOLDINGS
          raise InvalidResponse, "MeroShare portfolio exceeds #{MAX_HOLDINGS} holdings" if rows.length > MAX_HOLDINGS
          break if rows.length >= total_items
          raise InvalidResponse, "MeroShare portfolio pagination ended early" if page_rows.empty?

          page += 1
        end

        first_page.merge("meroShareMyPortfolio" => rows, "totalItems" => rows.length)
      end

      def wacc_report(demat:)
        payload = post_json(WACC_PATH, { "demat" => demat }, max_bytes: MAX_WACC_BYTES)
        raise InvalidResponse, "MeroShare returned invalid WACC data" unless payload.is_a?(Hash)

        payload
      end

      def build_snapshot(detail:, demat:, portfolio:, wacc:)
        wacc_by_scrip = Array(wacc["waccReportResponse"]).filter_map do |row|
          next unless row.is_a?(Hash)

          normalized_row = row.stringify_keys
          ticker = normalized_row["scrip"].to_s.strip.upcase
          [ ticker, normalized_row ] if ticker.present?
        end.to_h

        holdings = portfolio.fetch("meroShareMyPortfolio").map do |raw_holding|
          raise InvalidResponse, "MeroShare returned an invalid holding" unless raw_holding.is_a?(Hash)

          holding = raw_holding.stringify_keys
          ticker = holding["script"].to_s.strip.upcase
          wacc_row = wacc_by_scrip.fetch(ticker, {})

          {
            ticker: ticker,
            name: holding["scriptDesc"],
            quantity: holding["currentBalance"],
            market_price: holding["lastTransactionPrice"].presence || holding["previousClosingPrice"],
            market_value: holding["valueOfLastTransPrice"].presence ||
              holding["valueAsOfLastTransactionPrice"].presence ||
              holding["valueOfPrevClosingPrice"].presence ||
              holding["valueAsOfPreviousClosingPrice"],
            wacc_rate: wacc_row["averageBuyRate"]
          }.compact
        end

        {
          snapshot_at: clock.call.iso8601,
          accounts: [ {
            boid: demat,
            name: account_name(detail, demat),
            currency: "NPR",
            total_value: portfolio["totalValueOfLastTransPrice"].presence ||
              portfolio["totalValueAsOfLastTransactionPrice"].presence ||
              portfolio["totalValueOfPrevClosingPrice"].presence ||
              portfolio["totalValueAsOfPreviousClosingPrice"],
            complete: true,
            holdings: holdings
          }.compact ]
        }
      end

      def account_name(detail, demat)
        name = detail.values_at("name", "clientName", "fullName").find(&:present?)
        name.to_s.strip.presence || "MeroShare DEMAT •••• #{demat.last(4)}"
      end

      def normalized_demat(value)
        demat = value.to_s.gsub(/\D/, "")
        raise InvalidResponse, "MeroShare profile did not include a valid 16-digit DEMAT" unless demat.match?(/\A\d{16}\z/)

        demat
      end

      def validate_credentials!
        unless integer_value(client_id).to_i.positive? && username.present? && password.present?
          raise ConfigurationError, "MeroShare DP, username, and password are required"
        end
      end

      def get_json(path, authenticated: true, max_bytes:)
        parse_json(perform_request(:get, path, authenticated:, max_bytes:))
      end

      def post_json(path, body, authenticated: true, max_bytes:)
        parse_json(perform_request(:post, path, body:, authenticated:, max_bytes:))
      end

      def perform_request(method, path, body: nil, authenticated: true, max_bytes:, authentication_request: false)
        response = client.public_send(method, path) do |request|
          request.headers["Authorization"] = @authorization if authenticated
          request.body = body if body
        end

        status = response.status.to_i
        if authentication_request && [ 400, 401, 403 ].include?(status)
          raise AuthenticationError, "MeroShare rejected the supplied credentials"
        end
        raise AuthenticationError, "The MeroShare session was rejected" if [ 401, 403 ].include?(status)
        raise ProviderUnavailable, "MeroShare is rate limiting requests" if status == 429
        raise ProviderUnavailable, "MeroShare is temporarily unavailable" if status >= 500
        raise InvalidResponse, "MeroShare request failed with HTTP #{status}" unless status.between?(200, 299)

        if response.body.to_s.bytesize > max_bytes
          raise InvalidResponse, "MeroShare response exceeded the allowed size"
        end

        response
      rescue Faraday::TimeoutError, Faraday::ConnectionFailed => error
        raise ProviderUnavailable, "Could not reach MeroShare: #{error.class.name}"
      rescue Faraday::Error => error
        raise ProviderUnavailable, "MeroShare request failed: #{error.class.name}"
      end

      def parse_json(response)
        JSON.parse(response.body.to_s)
      rescue JSON::ParserError
        raise InvalidResponse, "MeroShare returned invalid JSON"
      end

      def integer_value(value)
        Integer(value, exception: false)
      end

      def build_client
        Faraday.new(
          url: BASE_URL,
          ssl: self.class.faraday_ssl_options,
          request: { timeout: HTTP_TIMEOUT, open_timeout: HTTP_OPEN_TIMEOUT }
        ) do |faraday|
          faraday.request :retry, {
            max: 2,
            interval: 0.5,
            interval_randomness: 0.5,
            backoff_factor: 2,
            exceptions: Faraday::Retry::Middleware::DEFAULT_EXCEPTIONS + [ Faraday::ConnectionFailed ]
          }
          faraday.request :json
          faraday.headers["Accept"] = "application/json"
          faraday.headers["User-Agent"] = "Sure MeroShare read-only portfolio importer"
        end
      end
  end
end

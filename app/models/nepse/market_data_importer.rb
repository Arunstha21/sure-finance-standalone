# frozen_string_literal: true

require "bigdecimal"
require "csv"

# Imports the latest published NEPSE close for the securities that Sure already
# tracks. The source is a public, dated CSV archive; it is deliberately kept
# separate from the generic security providers so a single market snapshot is
# downloaded once instead of once per holding.
class Nepse::MarketDataImporter
  extend SslConfigurable

  ArchiveError = Class.new(StandardError)

  Result = Data.define(
    :source_date,
    :source_url,
    :prices_inserted,
    :securities_matched,
    :skipped_rows
  )

  NEPSE_TIME_ZONE = "Asia/Kathmandu"
  CURRENCY = "NPR"
  CSV_BASE_URL = "https://omitnomis.github.io/ShareSansarScraper/Data"
  MANIFEST_URL = "#{CSV_BASE_URL}/list_of_csv_files.txt"
  FILE_NAME_PATTERN = /\A(?<year>\d{4})_(?<month>\d{2})_(?<day>\d{2})\.csv\z/
  TICKER_PATTERN = /\A[A-Z0-9][A-Z0-9._-]{0,31}\z/
  HTTP_TIMEOUT = 15
  HTTP_OPEN_TIMEOUT = 5
  MAX_MANIFEST_BYTES = 1.megabyte
  MAX_CSV_BYTES = 5.megabytes

  def initialize(client: nil, current_time: -> { Time.current })
    @client = client || build_client
    @current_time = current_time
  end

  def import_latest
    securities_by_ticker = tracked_securities_by_ticker
    return empty_result if securities_by_ticker.empty?

    file_name, source_date = latest_file
    source_url = csv_url_for(file_name)
    rows, skipped_rows = price_rows(
      fetch(source_url, max_bytes: MAX_CSV_BYTES),
      source_date: source_date,
      securities_by_ticker: securities_by_ticker
    )

    inserted = if rows.empty?
      0
    else
      Security::Price.insert_all(
        rows,
        unique_by: :index_security_prices_on_security_id_and_date_and_currency,
        returning: %w[id]
      ).rows.length
    end

    Result.new(
      source_date: source_date,
      source_url: source_url,
      prices_inserted: inserted,
      securities_matched: rows.length,
      skipped_rows: skipped_rows
    )
  end

  private
    attr_reader :client, :current_time

    def tracked_securities_by_ticker
      Security.where(exchange_operating_mic: Security::NEPSE_OPERATING_MIC)
              .index_by { |security| security.ticker.upcase }
    end

    def empty_result
      Result.new(
        source_date: nil,
        source_url: nil,
        prices_inserted: 0,
        securities_matched: 0,
        skipped_rows: 0
      )
    end

    def latest_file
      candidates = fetch(MANIFEST_URL, max_bytes: MAX_MANIFEST_BYTES)
        .each_line
        .filter_map { |line| parse_file_name(line.strip) }
        .select { |date, _file_name| date <= market_date }

      latest = candidates.max_by(&:first)
      raise ArchiveError, "No valid NEPSE CSV was found in the archive manifest" unless latest

      latest.reverse
    end

    def parse_file_name(file_name)
      match = FILE_NAME_PATTERN.match(file_name)
      return unless match

      date = Date.new(match[:year].to_i, match[:month].to_i, match[:day].to_i)
      [ date, file_name ]
    rescue Date::Error
      nil
    end

    def market_date
      current_time.call.in_time_zone(NEPSE_TIME_ZONE).to_date
    end

    def csv_url_for(file_name)
      "#{CSV_BASE_URL}/#{file_name}"
    end

    def fetch(url, max_bytes:)
      response = client.get(url)
      unless response.success?
        raise ArchiveError, "NEPSE archive request failed with HTTP #{response.status}"
      end

      body = response.body.to_s
      if body.bytesize > max_bytes
        raise ArchiveError, "NEPSE archive response exceeded the #{max_bytes} byte limit"
      end

      body
    rescue Faraday::Error => error
      raise ArchiveError, "Could not reach the NEPSE archive: #{error.message}"
    end

    def price_rows(csv_body, source_date:, securities_by_ticker:)
      table = CSV.parse(
        csv_body,
        headers: true,
        header_converters: ->(header) { header.to_s.strip.downcase }
      )

      headers = table.headers.compact
      unless headers.include?("symbol") && (headers.include?("close") || headers.include?("ltp"))
        raise ArchiveError, "NEPSE archive CSV is missing Symbol and Close/LTP columns"
      end

      timestamp = Time.current
      rows_by_security_id = {}
      skipped_rows = 0

      table.each do |row|
        ticker = normalized_ticker(row["symbol"])
        security = ticker && securities_by_ticker[ticker]
        price = decimal_price(row["close"]) || decimal_price(row["ltp"])

        unless security && price
          skipped_rows += 1
          next
        end

        rows_by_security_id[security.id] = {
          security_id: security.id,
          date: source_date,
          price: price,
          currency: CURRENCY,
          provisional: false,
          created_at: timestamp,
          updated_at: timestamp
        }
      end

      [ rows_by_security_id.values, skipped_rows ]
    rescue CSV::MalformedCSVError => error
      raise ArchiveError, "Could not parse the NEPSE archive CSV: #{error.message}"
    end

    def normalized_ticker(value)
      ticker = value.to_s.strip.upcase
      ticker if TICKER_PATTERN.match?(ticker)
    end

    def decimal_price(value)
      numeric_value = value.to_s.delete(",").strip
      return unless numeric_value.match?(/\A\d+(?:\.\d+)?\z/)

      price = BigDecimal(numeric_value)
      price if price.positive?
    end

    def build_client
      Faraday.new(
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
        faraday.headers["Accept"] = "text/plain, text/csv"
        faraday.headers["User-Agent"] = "Sure NEPSE market-data importer"
      end
    end
end

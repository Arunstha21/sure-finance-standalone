require "test_helper"

class Nepse::MarketDataImporterTest < ActiveSupport::TestCase
  CSV_BASE_URL = Nepse::MarketDataImporter::CSV_BASE_URL

  setup do
    Security::Price.delete_all
    Security.where(exchange_operating_mic: Security::NEPSE_OPERATING_MIC).destroy_all
  end

  test "uses the newest non-future manifest entry and imports tracked XNEP close prices" do
    aclbsl = Security.create!(
      ticker: "ACLBSL",
      exchange_operating_mic: Security::NEPSE_OPERATING_MIC,
      country_code: "NP",
      offline: true
    )
    adbl = Security.create!(
      ticker: "ADBL",
      exchange_operating_mic: Security::NEPSE_OPERATING_MIC,
      country_code: "NP",
      offline: true
    )

    stub_archive(
      manifest: <<~MANIFEST,
        2026_08_09.csv
        2026_08_07.csv
        2026_08_06.csv
      MANIFEST
      csv: <<~CSV
        S.No,Symbol,Close,LTP,Turnover
        1,ACLBSL,917.00,917.00,"362,195.20"
        2,ADBL,,307.90,"14,051,047.00"
        3,UNTRACKED,100.00,100.00,1000
      CSV
    )

    result = importer.import_latest

    assert_equal Date.new(2026, 8, 7), result.source_date
    assert_equal "#{CSV_BASE_URL}/2026_08_07.csv", result.source_url
    assert_equal 2, result.prices_inserted
    assert_equal 2, result.securities_matched
    assert_equal 1, result.skipped_rows

    assert_equal BigDecimal("917.00"), aclbsl.prices.find_by!(date: result.source_date).price
    assert_equal BigDecimal("307.90"), adbl.prices.find_by!(date: result.source_date).price
    assert_equal "NPR", aclbsl.prices.find_by!(date: result.source_date).currency
    assert_requested(:get, "#{CSV_BASE_URL}/2026_08_07.csv", times: 1)
    assert_not_requested(:get, "#{CSV_BASE_URL}/2026_08_09.csv")
  end

  test "is idempotent and preserves an existing price for the same market date" do
    security = Security.create!(
      ticker: "ACLBSL",
      exchange_operating_mic: Security::NEPSE_OPERATING_MIC,
      country_code: "NP",
      offline: true
    )
    Security::Price.create!(
      security: security,
      date: Date.new(2026, 8, 7),
      price: BigDecimal("900.00"),
      currency: "NPR"
    )

    stub_archive(
      manifest: "2026_08_07.csv\n",
      csv: "Symbol,Close,LTP\nACLBSL,917.00,917.00\n"
    )

    result = importer.import_latest

    assert_equal 0, result.prices_inserted
    assert_equal BigDecimal("900.00"), security.prices.find_by!(date: result.source_date).price
  end

  test "does not make an archive request when Sure is not tracking an XNEP security" do
    result = importer.import_latest

    assert_nil result.source_date
    assert_equal 0, result.prices_inserted
    assert_equal 0, result.securities_matched
  end

  test "raises a clear error when the manifest has no non-future CSV" do
    stub_request(:get, Nepse::MarketDataImporter::MANIFEST_URL).to_return(
      status: 200,
      body: "2026_08_09.csv\nnot-a-csv.txt\n"
    )
    Security.create!(
      ticker: "ACLBSL",
      exchange_operating_mic: Security::NEPSE_OPERATING_MIC,
      country_code: "NP",
      offline: true
    )

    error = assert_raises(Nepse::MarketDataImporter::ArchiveError) { importer.import_latest }

    assert_match(/No valid NEPSE CSV/, error.message)
  end

  test "uses the most recent archived NEPSE close as a security's current price" do
    security = Security.create!(
      ticker: "ACLBSL",
      exchange_operating_mic: Security::NEPSE_OPERATING_MIC,
      country_code: "NP",
      offline: true
    )
    market_date = Time.current.in_time_zone("Asia/Kathmandu").to_date
    Security::Price.create!(
      security: security,
      date: market_date - 1.day,
      price: BigDecimal("917.00"),
      currency: "NPR"
    )

    assert_equal BigDecimal("917.00"), security.current_price.amount
    assert_equal "NPR", security.current_price.currency.iso_code
  end

  private
    def importer
      Nepse::MarketDataImporter.new(current_time: -> { Time.utc(2026, 8, 8, 12, 0, 0) })
    end

    def stub_archive(manifest:, csv:)
      stub_request(:get, Nepse::MarketDataImporter::MANIFEST_URL).to_return(status: 200, body: manifest)
      stub_request(:get, "#{CSV_BASE_URL}/2026_08_07.csv").to_return(status: 200, body: csv)
    end
end

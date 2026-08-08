require "test_helper"

class ImportNepseMarketDataJobTest < ActiveJob::TestCase
  test "imports the latest NEPSE archive snapshot" do
    result = Nepse::MarketDataImporter::Result.new(
      source_date: Date.new(2026, 8, 7),
      source_url: "https://example.test/2026_08_07.csv",
      prices_inserted: 2,
      securities_matched: 2,
      skipped_rows: 1
    )
    importer = mock("nepse_market_data_importer")

    Nepse::MarketDataImporter.expects(:new).returns(importer)
    importer.expects(:import_latest).returns(result)

    assert_equal result, ImportNepseMarketDataJob.perform_now
  end
end

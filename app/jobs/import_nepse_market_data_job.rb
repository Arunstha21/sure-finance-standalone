# frozen_string_literal: true

# Imports the latest archive snapshot once for all NEPSE securities currently
# tracked in Sure. This is intentionally separate from the generic market-data
# job because the archive publishes one full-market CSV per session.
class ImportNepseMarketDataJob < ApplicationJob
  queue_as :scheduled
  sidekiq_options lock: :until_executed, on_conflict: :log

  def perform
    result = Nepse::MarketDataImporter.new.import_latest

    if result.source_date
      Rails.logger.info(
        "Imported NEPSE market data date=#{result.source_date} " \
        "matched=#{result.securities_matched} inserted=#{result.prices_inserted} " \
        "skipped=#{result.skipped_rows}"
      )
    else
      Rails.logger.info("Skipped NEPSE market-data import because no XNEP securities are tracked")
    end

    result
  end
end

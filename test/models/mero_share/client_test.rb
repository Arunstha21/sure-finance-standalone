# frozen_string_literal: true

require "test_helper"

class MeroShare::ClientTest < ActiveSupport::TestCase
  test "loads and normalizes the public DP list without authorization" do
    stub_request(:get, url_for(MeroShare::Client::CAPITALS_PATH)).to_return(
      status: 200,
      body: [
        { code: "20600", id: 1315, name: "AAKASHBHAIRAB SECURITIES LIMITED" },
        { code: "19000", id: 1287, name: "AAKASH CAPITAL LIMITED" },
        { code: "", id: nil, name: "Invalid" }
      ].to_json
    )

    capitals = MeroShare::Client.new.capitals

    assert_equal [ 1287, 1315 ], capitals.pluck("id")
    assert_equal "19000", capitals.first.fetch("code")
    assert_requested(:get, url_for(MeroShare::Client::CAPITALS_PATH)) do |request|
      request.headers["Authorization"].blank?
    end
  end

  test "authenticates and builds an importer snapshot from profile portfolio and WACC" do
    stub_auth
    stub_request(:get, url_for(MeroShare::Client::OWN_DETAIL_PATH))
      .with(headers: authorization_header)
      .to_return(
        status: 200,
        body: { demat: "1301090002224896", clientCode: "10900", name: "Personal DEMAT" }.to_json
      )
    stub_portfolio_page(
      page: 1,
      total_items: 2,
      rows: [ portfolio_row("BGWT", quantity: 11, price: "556.0", value: 6116) ],
      total_value: 10_116
    )
    stub_portfolio_page(
      page: 2,
      total_items: 2,
      rows: [ portfolio_row("NABIL", quantity: 10, price: "400.0", value: 4000) ],
      total_value: 10_116
    )
    stub_transaction_page(
      page: 1,
      total_items: 2,
      rows: [ transaction_row("BGWT", credit: "17.0", debit: "-", quantity: "17.0", date: "2026-08-07T00:00:00Z") ]
    )
    stub_transaction_page(
      page: 2,
      total_items: 2,
      rows: [ transaction_row("NABIL", credit: "-", debit: "10.0", quantity: "10.0", date: "2026-08-06T00:00:00Z") ]
    )
    stub_request(:post, url_for(MeroShare::Client::WACC_PATH))
      .with(
        headers: authorization_header,
        body: { demat: "1301090002224896" }.to_json
      )
      .to_return(
        status: 200,
        body: {
          isWaccPending: false,
          waccReportResponse: [
            { scrip: "BGWT", averageBuyRate: 114.5455, totalQuantity: 11 },
            { scrip: "NABIL", averageBuyRate: 350, totalQuantity: 10 }
          ]
        }.to_json
      )

    snapshot = client.portfolio_snapshot
    account = snapshot.fetch(:accounts).first

    assert_equal "2026-08-08T12:00:00Z", snapshot.fetch(:snapshot_at)
    assert_equal "1301090002224896", account.fetch(:boid)
    assert_equal "Personal DEMAT", account.fetch(:name)
    assert_equal 10_116, account.fetch(:total_value)
    assert account.fetch(:complete)
    assert_equal [ "BGWT", "NABIL" ], account.fetch(:holdings).pluck(:ticker)
    assert_equal 114.5455, account.fetch(:holdings).first.fetch(:wacc_rate)
    assert_equal [ "BGWT", "NABIL" ], account.fetch(:transactions).pluck(:ticker)
    assert_equal [ "Buy", "Sell" ], account.fetch(:transactions).pluck(:activity_label)
    assert_equal [ 17, -10 ], account.fetch(:transactions).pluck(:quantity).map(&:to_i)
    assert_in_delta 114.5455, account.fetch(:transactions).first.fetch(:wacc_rate).to_f
    assert_in_delta 1947.2735, account.fetch(:transactions).first.fetch(:estimated_value).to_f

    assert_requested(:post, url_for(MeroShare::Client::AUTH_PATH), times: 1) do |request|
      JSON.parse(request.body) == {
        "clientId" => 1287,
        "username" => "mero-user",
        "password" => "secret-password"
      } && request.headers["Authorization"].blank?
    end
    assert_requested(:post, url_for(MeroShare::Client::PORTFOLIO_PATH), times: 2)
    assert_requested(:post, url_for(MeroShare::Client::TRANSACTIONS_PATH), times: 2)
  end

  test "raises a safe authentication error when CDSC rejects credentials" do
    stub_request(:post, url_for(MeroShare::Client::AUTH_PATH)).to_return(status: 401, body: "{}")

    assert_raises(MeroShare::Client::AuthenticationError) { client.portfolio_snapshot }
  end

  test "rejects an authentication response without an authorization header" do
    stub_request(:post, url_for(MeroShare::Client::AUTH_PATH)).to_return(status: 200, body: "{}")

    assert_raises(MeroShare::Client::InvalidResponse) { client.portfolio_snapshot }
  end

  private

    def client
      MeroShare::Client.new(
        client_id: 1287,
        username: "mero-user",
        password: "secret-password",
        clock: -> { Time.utc(2026, 8, 8, 12, 0, 0) }
      )
    end

    def stub_auth
      stub_request(:post, url_for(MeroShare::Client::AUTH_PATH)).to_return(
        status: 200,
        body: "{}",
        headers: { "Authorization" => "Bearer cdsctoken" }
      )
    end

    def stub_portfolio_page(page:, total_items:, rows:, total_value:)
      stub_request(:post, url_for(MeroShare::Client::PORTFOLIO_PATH))
        .with(
          headers: authorization_header,
          body: {
            sortBy: "script",
            demat: [ "1301090002224896" ],
            clientCode: "10900",
            page: page,
            size: 200,
            sortAsc: true
          }.to_json
        )
        .to_return(
          status: 200,
          body: {
            meroShareMyPortfolio: rows,
            totalItems: total_items,
            totalValueOfLastTransPrice: total_value
          }.to_json
        )
    end

    def stub_transaction_page(page:, total_items:, rows:)
      stub_request(:post, url_for(MeroShare::Client::TRANSACTIONS_PATH))
        .with(
          headers: authorization_header,
          body: {
            boid: "1301090002224896",
            clientCode: "10900",
            script: nil,
            requestTypeScript: false,
            page: page,
            size: 200
          }.to_json
        )
        .to_return(
          status: 200,
          body: {
            totalItems: total_items,
            transactionView: rows
          }.to_json
        )
    end

    def portfolio_row(ticker, quantity:, price:, value:)
      {
        currentBalance: quantity,
        lastTransactionPrice: price,
        previousClosingPrice: price,
        script: ticker,
        scriptDesc: "#{ticker} LTD. - ORDINARY SHARE",
        valueOfLastTransPrice: value
      }
    end

    def transaction_row(ticker, credit:, debit:, quantity:, date:)
      {
        balAfterTrans: 39,
        creditQty: credit,
        debitQty: debit,
        historyDesc: "ON-CR TD:875581 TX:756357 SET:1211002026151",
        script: ticker,
        scriptDesc: "#{ticker} LTD. - ORDINARY SHARE",
        tranactionQty: quantity,
        transCode: "2246",
        transactionDate: date
      }
    end

    def authorization_header
      { "Authorization" => "Bearer cdsctoken" }
    end

    def url_for(path)
      "#{MeroShare::Client::BASE_URL}#{path}"
    end
end

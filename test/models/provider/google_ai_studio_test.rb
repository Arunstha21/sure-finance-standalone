require "test_helper"

class Provider::GoogleAiStudioTest < ActiveSupport::TestCase
  API_URL = "https://generativelanguage.googleapis.com/v1beta/models/gemini-3.5-flash-lite:generateContent"

  setup do
    @subject = Provider::GoogleAiStudio.new("test-google-key", model: "gemini-3.5-flash-lite")
  end

  test "supports the configured Gemini and Gemma models" do
    assert @subject.supports_model?("gemini-3.5-flash-lite")
    assert @subject.supports_model?("gemma-4-31b-it")
    assert_not @subject.supports_model?("gpt-4.1")
  end

  test "makes a native generateContent request and parses the response" do
    stub_request(:post, API_URL).to_return(
      status: 200,
      body: {
        responseId: "response-1",
        model: "gemini-3.5-flash-lite",
        candidates: [ {
          content: {
            role: "model",
            parts: [ { text: "Yes" } ]
          },
          finishReason: "STOP"
        } ],
        usageMetadata: {
          promptTokenCount: 10,
          candidatesTokenCount: 2,
          totalTokenCount: 12
        }
      }.to_json,
      headers: { "Content-Type" => "application/json" }
    )

    response = @subject.chat_response(
      "Respond with one word: Yes",
      model: "gemini-3.5-flash-lite",
      instructions: "Be concise.",
      conversation: [ { role: "user", content: "Earlier question" } ]
    )

    assert response.success?
    assert_equal "response-1", response.data.id
    assert_equal "Yes", response.data.messages.first.output_text

    assert_requested(:post, API_URL, times: 1) do |request|
      assert_equal "test-google-key", request.headers["X-Goog-Api-Key"]
      body = JSON.parse(request.body)
      assert_equal "Earlier question", body.dig("contents", 0, "parts", 0, "text")
      assert_equal "Respond with one word: Yes", body.dig("contents", 1, "parts", 0, "text")
      assert_equal "Be concise.", body.dig("systemInstruction", "parts", 0, "text")
    end
  end

  test "normalizes function calls and sends function results on the follow-up request" do
    prompt = "What is my net worth?"
    functions = [ {
      name: "get_net_worth",
      description: "Gets a user's net worth",
      params_schema: { type: "object", properties: {}, required: [], additionalProperties: false },
      strict: true
    } ]

    stub_request(:post, API_URL).to_return(
      {
        status: 200,
        body: {
          responseId: "response-1",
          candidates: [ {
            content: {
              role: "model",
              parts: [ {
                functionCall: { name: "get_net_worth", args: { currency: "USD" }, id: "call-1" },
                thoughtSignature: "signature-1"
              } ]
            },
            finishReason: "STOP"
          } ]
        }.to_json
      },
      {
        status: 200,
        body: {
          responseId: "response-2",
          candidates: [ {
            content: {
              role: "model",
              parts: [ { text: "Your net worth is $10,000." } ]
            },
            finishReason: "STOP"
          } ]
        }.to_json
      }
    )

    first_response = @subject.chat_response(
      prompt,
      model: "gemini-3.5-flash-lite",
      functions: functions,
      conversation: [ { role: "user", content: prompt } ]
    )

    function_request = first_response.data.function_requests.first
    assert first_response.success?
    assert_equal "get_net_worth", function_request.function_name
    assert_equal "call-1", function_request.call_id
    assert_equal({ "currency" => "USD" }, JSON.parse(function_request.function_args))

    second_response = @subject.chat_response(
      prompt,
      model: "gemini-3.5-flash-lite",
      function_results: [ {
        call_id: function_request.call_id,
        name: function_request.function_name,
        output: { amount: 10000, currency: "USD" }
      } ],
      conversation: [ { role: "user", content: prompt } ]
    )

    assert second_response.success?
    assert_equal "Your net worth is $10,000.", second_response.data.messages.first.output_text

    assert_requested(:post, API_URL, times: 2)
    request_bodies = WebMock::RequestRegistry.instance.requested_signatures.hash.keys.map(&:body).compact
    follow_up_body = request_bodies.map { |body| JSON.parse(body) }.find do |body|
      body.dig("contents", -1, "parts", 0, "functionResponse").present?
    end
    model_part = follow_up_body.dig("contents", -2, "parts", 0)
    function_response = follow_up_body.dig("contents", -1, "parts", 0, "functionResponse")
    assert_equal "signature-1", model_part["thoughtSignature"]
    assert_equal "call-1", model_part.dig("functionCall", "id")
    assert_equal "get_net_worth", function_response["name"]
    assert_equal "call-1", function_response["id"]
    assert_equal({ "amount" => 10000, "currency" => "USD" }, function_response["response"])
  end

  test "removes JSON Schema keywords Gemini does not support from function declarations" do
    params_schema = {
      type: "object",
      additionalProperties: false,
      properties: {
        accounts: {
          type: "array",
          minItems: 1,
          uniqueItems: true,
          items: {
            type: "object",
            additionalProperties: false,
            properties: { name: { type: "string" } }
          }
        }
      }
    }

    tools = @subject.send(:build_tools, [ {
      name: "get_accounts",
      description: "Gets accounts",
      params_schema: params_schema
    } ])
    normalized_schema = tools.dig(0, "functionDeclarations", 0, "parameters")

    assert_equal "object", normalized_schema[:type]
    assert_equal 1, normalized_schema.dig(:properties, :accounts, :minItems)
    assert_not_includes JSON.generate(normalized_schema), "additionalProperties"
    assert_not_includes JSON.generate(normalized_schema), "uniqueItems"

    assert_equal false, params_schema[:additionalProperties]
    assert_equal true, params_schema.dig(:properties, :accounts, :uniqueItems)
  end

  test "returns a provider error for a failed Google API request" do
    stub_request(:post, API_URL).to_return(
      status: 400,
      body: { error: { message: "Invalid API key" } }.to_json
    )

    response = @subject.chat_response("Hello", model: "gemini-3.5-flash-lite")

    assert_not response.success?
    assert_instance_of Provider::GoogleAiStudio::Error, response.error
    assert_match(/Invalid API key/, response.error.message)
  end
end

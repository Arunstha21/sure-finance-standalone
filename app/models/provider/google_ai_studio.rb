require "json"
require "net/http"
require "securerandom"
require "uri"

class Provider::GoogleAiStudio < Provider
  include LlmConcept

  Error = Class.new(Provider::Error)

  API_BASE_URL = "https://generativelanguage.googleapis.com/v1beta"
  DEFAULT_MODEL = "gemini-3.5-flash-lite"
  SUPPORTED_MODELS = %w[
    gemini-3.5-flash-lite
    gemma-4-31b-it
  ].freeze
  UNSUPPORTED_FUNCTION_SCHEMA_KEYWORDS = %w[additionalProperties uniqueItems].freeze
  DEFAULT_REQUEST_TIMEOUT = 60

  class << self
    def configured?
      api_key.present?
    end

    def api_key
      ENV["GOOGLE_AI_STUDIO_API_KEY"].presence ||
        ENV["GEMINI_API_KEY"].presence ||
        Setting.google_ai_studio_api_key.presence
    end

    def effective_model
      ENV["GOOGLE_AI_STUDIO_MODEL"].presence ||
        Setting.google_ai_studio_model.presence ||
        DEFAULT_MODEL
    end

    def supported_model?(model)
      SUPPORTED_MODELS.include?(model.to_s)
    end
  end

  def initialize(api_key, model: nil, request_timeout: nil)
    @api_key = api_key
    @default_model = model.presence || self.class.effective_model
    timeout = request_timeout || ENV.fetch("GOOGLE_AI_STUDIO_REQUEST_TIMEOUT", DEFAULT_REQUEST_TIMEOUT).to_i
    @request_timeout = timeout.positive? ? timeout : DEFAULT_REQUEST_TIMEOUT
  end

  def supports_model?(model)
    self.class.supported_model?(model)
  end

  def provider_name
    "Google AI Studio"
  end

  def supported_models_description
    SUPPORTED_MODELS.join(", ")
  end

  def chat_response(
    prompt,
    model:,
    instructions: nil,
    functions: [],
    function_results: [],
    streamer: nil,
    previous_response_id: nil,
    session_id: nil,
    user_identifier: nil,
    family: nil,
    conversation: []
  )
    # Google AI Studio's generateContent endpoint is request/response based.
    # The provider still emits the same normalized chunks as the other LLM
    # providers so the chat UI can render the response consistently.
    with_provider_response(error_transformer: method(:transform_error)) do
      effective_model = model.presence || @default_model
      raise Error, "Unsupported Google AI Studio model: #{effective_model}" unless supports_model?(effective_model)

      payload = build_payload(
        prompt: prompt,
        instructions: instructions,
        functions: functions,
        function_results: function_results,
        conversation: conversation
      )

      begin
        raw_response = request(model: effective_model, payload: payload)
        parsed, usage = parse_response(raw_response, model: effective_model)

        record_llm_usage(family: family, model: effective_model, usage: usage)
        emit_response(streamer, parsed, usage)

        parsed
      rescue => error
        record_llm_usage(family: family, model: effective_model, error: error)
        raise
      end
    end
  end

  private

    def transform_error(error)
      return error if error.is_a?(Error)

      Error.new(error.message)
    end

    def build_payload(prompt:, instructions:, functions:, function_results:, conversation:)
      payload = {
        "contents" => build_contents(
          prompt: prompt,
          conversation: conversation,
          function_results: function_results
        )
      }

      if instructions.present?
        payload["systemInstruction"] = {
          "parts" => [ { "text" => instructions } ]
        }
      end

      tools = build_tools(functions)
      payload["tools"] = tools if tools.present?

      payload
    end

    def build_contents(prompt:, conversation:, function_results:)
      contents = normalize_conversation(conversation)

      unless contents.last&.dig("role") == "user" && contents.last.dig("parts", 0, "text") == prompt.to_s
        contents << {
          "role" => "user",
          "parts" => [ { "text" => prompt.to_s } ]
        }
      end

      if function_results.present?
        if @pending_model_parts.present?
          contents << {
            "role" => "model",
            "parts" => @pending_model_parts
          }
        end

        contents << {
          "role" => "user",
          "parts" => function_results.map do |function_result|
            {
              "functionResponse" => {
                "name" => function_result[:name] || function_result["name"],
                "response" => normalize_function_response(function_result[:output] || function_result["output"]),
                "id" => function_result[:call_id] || function_result["call_id"]
              }.compact
            }
          end
        }
      end

      contents
    end

    def normalize_conversation(conversation)
      Array(conversation).filter_map do |message|
        content = message[:content] || message["content"]
        next if content.blank?

        role = message[:role] || message["role"]
        {
          "role" => role.to_s == "assistant" ? "model" : "user",
          "parts" => [ { "text" => content.to_s } ]
        }
      end
    end

    def normalize_function_response(output)
      case output
      when Hash
        output
      when String
        JSON.parse(output)
      when nil
        {}
      else
        { "result" => output }
      end
    rescue JSON::ParserError
      { "result" => output }
    end

    def build_tools(functions)
      return [] if functions.blank?

      [ {
        "functionDeclarations" => functions.map do |function|
          {
            "name" => function[:name] || function["name"],
            "description" => function[:description] || function["description"],
            "parameters" => gemini_function_schema(function[:params_schema] || function["params_schema"])
          }.compact
        end
      } ]
    end

    # Assistant function schemas are shared with OpenAI, which supports JSON
    # Schema keywords that Gemini's FunctionDeclaration schema rejects.
    def gemini_function_schema(schema)
      case schema
      when Hash
        schema.each_with_object({}) do |(key, value), normalized_schema|
          next if UNSUPPORTED_FUNCTION_SCHEMA_KEYWORDS.include?(key.to_s)

          normalized_schema[key] = gemini_function_schema(value)
        end
      when Array
        schema.map { |value| gemini_function_schema(value) }
      else
        schema
      end
    end

    def request(model:, payload:)
      uri = URI.parse("#{API_BASE_URL}/models/#{URI.encode_www_form_component(model)}:generateContent")
      http = Net::HTTP.new(uri.host, uri.port)
      http.use_ssl = uri.scheme == "https"
      http.open_timeout = @request_timeout
      http.read_timeout = @request_timeout
      http.write_timeout = @request_timeout if http.respond_to?(:write_timeout=)

      request = Net::HTTP::Post.new(uri)
      request["x-goog-api-key"] = @api_key
      request["Content-Type"] = "application/json"
      request.body = JSON.generate(payload)

      response = http.request(request)
      parsed_body = JSON.parse(response.body.presence || "{}")

      unless response.is_a?(Net::HTTPSuccess)
        message = parsed_body.dig("error", "message").presence || "Google AI Studio request failed with HTTP #{response.code}"
        raise Error.new(message, details: parsed_body)
      end

      parsed_body
    rescue JSON::ParserError => error
      raise Error, "Google AI Studio returned invalid JSON: #{error.message}"
    rescue Net::OpenTimeout, Net::ReadTimeout, Net::WriteTimeout => error
      raise Error, "Google AI Studio request timed out: #{error.message}"
    end

    def parse_response(raw_response, model:)
      candidate = raw_response.dig("candidates", 0)
      raise Error, "Google AI Studio returned no response candidates" unless candidate.present?

      response_id = raw_response["responseId"].presence || SecureRandom.uuid
      parts = Array(candidate.dig("content", "parts"))
      text = parts.filter_map { |part| part["text"].presence }.join
      function_call_parts = parts.select do |part|
        part.dig("functionCall", "name").present?
      end
      function_calls = function_call_parts.map { |part| part["functionCall"] }

      # Keep the complete model parts, including any thought signature, for
      # the follow-up request. Gemini 3 requires these parts to be replayed
      # unchanged when manually constructing REST conversation history.
      @pending_model_parts = parts.presence if function_calls.present?

      function_requests = function_calls.each_with_index.map do |function_call, index|
        call_id = function_call["id"].presence || "#{response_id}-function-#{index}"

        ChatFunctionRequest.new(
          id: response_id,
          call_id: call_id,
          function_name: function_call["name"],
          function_args: JSON.generate(function_call["args"] || {})
        )
      end

      response = ChatResponse.new(
        id: response_id,
        model: raw_response["model"].presence || model,
        messages: text.present? ? [ ChatMessage.new(id: response_id, output_text: text) ] : [],
        function_requests: function_requests
      )

      usage = normalize_usage(raw_response["usageMetadata"])
      @pending_model_parts = nil if function_requests.empty?

      [ response, usage ]
    end

    def normalize_usage(usage)
      return nil if usage.blank?

      {
        "input_tokens" => usage["promptTokenCount"] || 0,
        "output_tokens" => usage["candidatesTokenCount"] || 0,
        "total_tokens" => usage["totalTokenCount"] || 0
      }
    end

    def emit_response(streamer, response, usage)
      return unless streamer.present?

      response.messages.each do |message|
        next if message.output_text.blank?

        streamer.call(ChatStreamChunk.new(type: "output_text", data: message.output_text, usage: nil))
      end

      streamer.call(ChatStreamChunk.new(type: "response", data: response, usage: usage))
    end

    def record_llm_usage(family:, model:, usage: nil, error: nil)
      return unless family

      if error.present?
        family.llm_usages.create!(
          provider: LlmUsage.infer_provider(model),
          model: model,
          operation: "chat",
          prompt_tokens: 0,
          completion_tokens: 0,
          total_tokens: 0,
          estimated_cost: nil,
          metadata: { "error" => error.message, "http_status_code" => extract_http_status_code(error) }
        )
        return
      end

      return if usage.blank?

      prompt_tokens = usage["input_tokens"] || 0
      completion_tokens = usage["output_tokens"] || 0
      total_tokens = usage["total_tokens"] || prompt_tokens + completion_tokens

      family.llm_usages.create!(
        provider: LlmUsage.infer_provider(model),
        model: model,
        operation: "chat",
        prompt_tokens: prompt_tokens,
        completion_tokens: completion_tokens,
        total_tokens: total_tokens,
        estimated_cost: LlmUsage.calculate_cost(
          model: model,
          prompt_tokens: prompt_tokens,
          completion_tokens: completion_tokens
        ),
        metadata: {}
      )
    rescue => error
      Rails.logger.error("Failed to record Google AI Studio usage: #{error.message}")
    end

    def extract_http_status_code(error)
      return error.code.to_i if error.respond_to?(:code) && error.code.to_s.match?(/\A\d{3}\z/)

      error.message.to_s[/\b(\d{3})\b/, 1]&.to_i
    end

    ChatMessage = Provider::LlmConcept::ChatMessage
    ChatStreamChunk = Provider::LlmConcept::ChatStreamChunk
    ChatResponse = Provider::LlmConcept::ChatResponse
    ChatFunctionRequest = Provider::LlmConcept::ChatFunctionRequest
end

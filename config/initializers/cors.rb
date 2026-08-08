# frozen_string_literal: true

# CORS configuration for API access from mobile clients (Flutter) and other external apps.
#
# This enables Cross-Origin Resource Sharing for the /api, /oauth, and /sessions endpoints,
# allowing the Flutter mobile client and other authorized clients to communicate
# with the Rails backend.

Rails.application.config.middleware.insert_before 0, Rack::Cors do
  # The MeroShare browser connector uses a short-lived pairing code and a
  # revocable connection token. Keep its CORS surface limited to extension
  # origins; it must not inherit the public mobile API policy below.
  allow do
    origins /\Achrome-extension:\/\/[a-p]{32}\z/, /\Amoz-extension:\/\/[a-z0-9-]+\z/i

    resource "/api/v1/mero_share/*",
      headers: %w[Content-Type X-MeroShare-Connection],
      methods: %i[post options],
      max_age: 600
  end

  allow do
    # Allow requests from any origin for API endpoints
    # Mobile apps and development environments need flexible CORS
    origins "*"

    # API endpoints for mobile client and third-party integrations
    resource %r{\A/api/(?!v1/mero_share/).*},
      headers: :any,
      methods: %i[get post put patch delete options head],
      expose: %w[X-Request-Id X-Runtime],
      max_age: 86400

    # OAuth endpoints for authentication flows
    resource "/oauth/*",
      headers: :any,
      methods: %i[get post put patch delete options head],
      expose: %w[X-Request-Id X-Runtime],
      max_age: 86400

    # Session endpoints for webview-based authentication
    resource "/sessions/*",
      headers: :any,
      methods: %i[get post delete options head],
      expose: %w[X-Request-Id X-Runtime],
      max_age: 86400
  end
end

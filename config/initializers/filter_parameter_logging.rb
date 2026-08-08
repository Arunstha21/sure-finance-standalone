# Be sure to restart your server when you modify this file.

# Configure parameters to be partially matched (e.g. passw matches password) and filtered from the log file.
# Use this to limit dissemination of sensitive information.
# See the ActiveSupport::ParameterFilter documentation for supported notations and behaviors.
Rails.application.config.filter_parameters += [
  :passw, :email, :secret, :token, :_key, :crypt, :salt, :certificate, :otp, :ssn, :openai_access_token, :google_ai_studio_api_key,
  :client_id, :consumer_key, :snaptrade_user_id, :snaptrade_user_secret,
  :pairing_code, :mero_share_connection, :mero_share_connection_token,
  :username, :mero_share_username, :mero_share_password, :authorization
]

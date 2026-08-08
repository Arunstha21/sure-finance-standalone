# frozen_string_literal: true

# Adapter metadata for MeroShare portfolios. Direct CDSC refreshes happen at the
# connection level, while this adapter owns each imported account's holdings.
class Provider::MeroShareAdapter < Provider::Base
  include Provider::InstitutionMetadata

  Provider::Factory.register("MeroShareAccount", self)

  def self.supported_account_types
    %w[Investment]
  end

  def provider_name
    "mero_share"
  end

  def institution_domain
    "meroshare.cdsc.com.np"
  end

  def institution_name
    "MeroShare"
  end

  def institution_url
    "https://meroshare.cdsc.com.np/"
  end
end

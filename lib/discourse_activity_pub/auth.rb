# frozen_string_literal: true

module DiscourseActivityPub
  class Auth
    include JsonLd
    include HasErrors

    attr_reader :domain
    attr_accessor :auth_id, :state

    def initialize(domain: nil)
      @domain = domain
    end

    def verify_client
      create_client if !client
      return auth_error("failed_to_create_client") if !client
      return true if check_client
      on_verify_client_failure
      auth_error("failed_to_verify_client")
    end

    def auth_type
      DiscourseActivityPubClient.auth_types[name.to_sym]
    end

    def client
      @client ||= DiscourseActivityPubClient.find_by(auth_type: auth_type, domain: domain)
    end

    def create_client
      credentials = register_client
      return nil unless credentials
      @client =
        DiscourseActivityPubClient.create!(
          auth_type: auth_type,
          domain: domain,
          credentials: credentials,
        )
    end

    def authorization
      @authorization ||= DiscourseActivityPubAuthorization.find_by(id: auth_id)
    end

    def success?
      errors.blank?
    end

    def check_client
      raise NotImplementedError
    end

    def register_client
      raise NotImplementedError
    end

    def on_verify_client_failure
    end

    def get_authorize_url
      raise NotImplementedError
    end

    def get_token(params)
      raise NotImplementedError
    end

    def get_actor_ap_id(token)
      raise NotImplementedError
    end

    def self.create_client(domain)
      new(domain: domain).create_client
    end

    def self.get_authorize_url(domain)
      new(domain: domain).get_authorize_url
    end

    def self.get_token(domain, params = {})
      new(domain: domain).get_token(params)
    end

    def self.get_actor_ap_id(domain, token)
      new(domain: domain).get_actor_ap_id(token)
    end

    protected

    def auth_error(key, opts = {})
      add_error(I18n.t("discourse_activity_pub.auth.error.#{key}", opts))
      nil
    end

    def request(path, verb: :post, body: nil, headers: nil, params: nil)
      uri = DiscourseActivityPub::URI.parse("https://#{domain}/#{path}")
      uri.query = ::URI.encode_www_form(params) if params

      request_headers = { "Host" => uri.host }
      request_headers["Content-Type"] = "application/json" if body
      if SiteSetting.activity_pub_send_user_agent
        request_headers[
          "User-Agent"
        ] = "Discourse-ActivityPub/#{::Discourse::VERSION::STRING} (+#{::Discourse.base_url})"
      end
      headers.each { |k, v| request_headers[k] = v } if headers

      request_uri = safe_request_uri(uri)
      return false unless request_uri

      begin
        uri = ::URI.parse(request_uri.to_s)
        response =
          FinalDestination::HTTP.start(
            uri.hostname,
            uri.port,
            use_ssl: uri.is_a?(::URI::HTTPS),
          ) do |http|
            http.send_request(verb.to_s.upcase, uri.request_uri, body&.to_json, request_headers)
          end
      rescue *FinalDestination::REQUEST_ERRORS => e
        add_error(e.class.name)
      end

      if response&.body && raw = parse_json_ld(response.body)
        body_hash = raw.with_indifferent_access if raw.is_a?(Hash)
      end

      if ![200, 201, 202].include?(response&.code&.to_i)
        if body_hash
          errors = [
            body_hash[:error],
            body_hash[:error_description],
            body_hash[:errors],
          ].flatten.compact
          errors.each { |error| add_error(error) }
        end
        return false
      end

      body_hash || true
    end

    def safe_request_uri(uri)
      return unless DiscourseActivityPub::URI.valid_url?(uri)
      return if uri.host.blank?

      return if FinalDestination::SSRFDetector.lookup_and_filter_ips(uri.host).blank?

      uri
    rescue FinalDestination::SSRFDetector::DisallowedIpError,
           FinalDestination::SSRFDetector::LookupFailedError,
           IPAddr::InvalidAddressError,
           SocketError,
           Timeout::Error
      nil
    end
  end
end

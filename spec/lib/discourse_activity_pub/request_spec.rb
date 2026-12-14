# frozen_string_literal: true

RSpec.describe DiscourseActivityPub::Request do
  let(:object) do
    {
      "@context": "https://www.w3.org/ns/activitystreams",
      id: "https://remote.com/u/angus",
      type: "Person",
      inbox: "https://remote.com/u/angus/inbox",
      outbox: "https://remote.com/u/angus/outbox",
    }.with_indifferent_access
  end

  context "with signature required" do
    let!(:keypair) { OpenSSL::PKey::RSA.new(2048) }
    let!(:actor) do
      Fabricate(
        :discourse_activity_pub_actor_person,
        private_key: keypair.to_pem,
        public_key: keypair.public_key.to_pem,
      )
    end
    let!(:target) { Fabricate(:discourse_activity_pub_actor_person, local: true) }

    before do
      SiteSetting.activity_pub_require_signed_requests = true
      freeze_time
    end

    after { unfreeze_time }

    def perform(actor_id: nil)
      described_class.new(actor_id: actor_id, uri: target.ap_id).perform(:get)
    end

    context "with an actor" do
      it "signs requests as the actor" do
        signature =
          build_signature(actor: actor, path: DiscourseActivityPub::URI.parse(target.ap_id).path)
        stub = stub_request(:get, target.ap_id).with(headers: { "Signature" => signature })
        perform(actor_id: actor.id)
        expect(stub).to have_been_requested.once
      end
    end

    context "without an actor" do
      it "signs requests as the application actor" do
        actor = DiscourseActivityPubActor.application
        signature =
          build_signature(actor: actor, path: DiscourseActivityPub::URI.parse(target.ap_id).path)
        stub = stub_request(:get, target.ap_id).with(headers: { "Signature" => signature })
        perform
        expect(stub).to have_been_requested.once
      end
    end
  end

  it "sends the query string unchanged" do
    url = "https://remote.com/u/angus/outbox?page=2&page=1&min_id=5&q=a%20b&flag"
    stub_request(:get, %r{\Ahttps://remote\.com/u/angus/outbox})

    response = described_class.new(uri: url).perform(:get)

    expect(response.env.url.request_uri).to eq(
      "/u/angus/outbox?page=2&page=1&min_id=5&q=a%20b&flag",
    )
  end

  it "sends a URL without a query string unchanged" do
    stub_request(:get, "https://remote.com/u/angus")

    response = described_class.new(uri: "https://remote.com/u/angus").perform(:get)

    expect(response.env.url.to_s).to eq("https://remote.com/u/angus")
  end

  describe "#expects" do
    context "with an unsafe destination" do
      it "does not perform the request" do
        request = described_class.new(uri: "https://127.0.0.1/admin")
        expect(request.perform(:get)).to eq(nil)
        expect(a_request(:get, "https://127.0.0.1/admin")).not_to have_been_made
      end
    end

    context "with no expectation" do
      it "returns the response" do
        stub_request(:get, "https://success.com").to_return(
          status: 401,
          body: { error: "Request failed" }.to_s,
        )

        request = described_class.new(uri: "https://success.com")
        response = request.perform(:get)
        expect(response.status).to eq(401)
        expect(response.body).to eq({ error: "Request failed" }.to_s)
      end
    end

    context "with a succesful expectation" do
      it "returns the response" do
        stub_request(:get, "https://success.com").to_return(
          status: 200,
          body: { success: "OK" }.to_s,
        )

        request = described_class.new(uri: "https://success.com")
        request.expects = described_class::SUCCESS_CODES
        response = request.perform(:get)
        expect(response.status).to eq(200)
        expect(response.body).to eq({ success: "OK" }.to_s)
      end
    end

    context "with a failed expectation" do
      let!(:response_body_error) { { error: "Request failed" }.to_s }

      before { setup_logging }
      after { teardown_logging }

      def perform_failed_request(response_body: response_body_error)
        stub_request(:get, "https://fail.com").to_return(status: 401, body: response_body)
        request = described_class.new(uri: "https://fail.com")
        request.expects = described_class::SUCCESS_CODES
        request.perform(:get)
      end

      it "returns nil" do
        expect(perform_failed_request).to eq(nil)
      end

      it "logs the request response" do
        perform_failed_request
        expect(@fake_logger.warnings.first).to match(
          I18n.t(
            "discourse_activity_pub.request.error.request_to_failed",
            method: "GET",
            uri: "https://fail.com",
            message: response_body_error,
          ),
        )
      end

      it "truncates a long response body in logged message" do
        perform_failed_request(response_body: "#{"a" * 300}")
        expect(@fake_logger.warnings.first).to match(
          I18n.t(
            "discourse_activity_pub.request.error.request_to_failed",
            method: "GET",
            uri: "https://fail.com",
            message: "#{"a" * 200}",
          ),
        )
      end
    end
  end

  describe "User-Agent header" do
    let(:uri) { "https://remote.com/u/angus" }

    context "when activity_pub_send_user_agent is enabled" do
      before { SiteSetting.activity_pub_send_user_agent = true }

      it "includes User-Agent header with Discourse version and base URL" do
        request = described_class.new(uri: uri)
        expect(request.headers["User-Agent"]).to eq(
          "Discourse-ActivityPub/#{Discourse::VERSION::STRING} (+#{Discourse.base_url})",
        )
      end
    end

    context "when activity_pub_send_user_agent is disabled" do
      before { SiteSetting.activity_pub_send_user_agent = false }

      it "does not include User-Agent header" do
        request = described_class.new(uri: uri)
        expect(request.headers).not_to have_key("User-Agent")
      end
    end
  end

  describe "#get_json_ld" do
    context "with a successful response" do
      before do
        stub_request(:get, object[:id]).with(
          headers: {
            "Accept" => DiscourseActivityPub::JsonLd.content_type_header,
          },
        ).to_return(
          status: 200,
          body: object.to_json,
          headers: {
            "Content-Type" => DiscourseActivityPub::JsonLd.content_type_header,
          },
        )
      end

      it "returns json ld" do
        expect(described_class.get_json_ld(uri: object[:id])).to eq(object)
      end
    end

    context "with an error response" do
      before do
        stub_request(:get, object[:id]).with(
          headers: {
            "Accept" => DiscourseActivityPub::JsonLd.content_type_header,
          },
        ).to_return(status: 404)
      end

      it "returns nothing" do
        expect(described_class.get_json_ld(uri: object[:id])).to eq(nil)
      end
    end

    context "with a redirect" do
      before do
        url2 = "https://newexternal.com/u/angus"
        stub_request(:get, object[:id]).with(
          headers: {
            "Accept" => DiscourseActivityPub::JsonLd.content_type_header,
          },
        ).to_return(status: 302, body: "", headers: { location: url2 })
        stub_request(:get, url2).to_return(
          status: 200,
          body: object.to_json,
          headers: {
            "Content-Type" => DiscourseActivityPub::JsonLd.content_type_header,
          },
        )
      end

      it "returns json ld" do
        expect(described_class.get_json_ld(uri: object[:id])).to eq(object)
      end
    end

    context "with a redirect to an unsafe destination" do
      it "does not follow the redirect" do
        FinalDestination::SSRFDetector
          .expects(:lookup_and_filter_ips)
          .with("remote.com")
          .returns(["93.184.216.34"])

        stub_request(:get, object[:id]).to_return(
          status: 302,
          body: "",
          headers: {
            "Location" => "https://127.0.0.1/admin",
          },
        )

        expect(described_class.get_json_ld(uri: object[:id])).to eq(nil)
        expect(a_request(:get, "https://127.0.0.1/admin")).not_to have_been_made
      end
    end
  end

  describe "#post_json_ld" do
    let(:accept_json) do
      {
        "@context": "https://www.w3.org/ns/activitystreams",
        id: "https://forum.com/c/announcements#activity/accept/#{SecureRandom.hex(8)}",
        type: "Accept",
        actor: "https://forum.com/c/announcements",
        object: "https://remote.com/activity/follow/#{SecureRandom.hex(8)}",
        to: "https://remote.com/u/angus/inbox",
      }.with_indifferent_access
    end
    let(:post_headers) do
      {
        "Content-Type" => DiscourseActivityPub::JsonLd.content_type_header,
        "Digest" => "SHA-256=#{Digest::SHA256.base64digest(accept_json.to_json)}",
        "Host" => "remote.com",
        "Date" => Time.now.utc.httpdate,
      }
    end

    context "with a successful response" do
      before do
        stub_request(:post, object[:inbox]).with(
          headers: post_headers,
          body: accept_json.to_json,
        ).to_return(status: 200)
      end

      it "returns true" do
        expect(described_class.post_json_ld(uri: object[:inbox], body: accept_json)).to eq(true)
      end
    end

    context "with an error response" do
      before do
        stub_request(:post, object[:inbox]).with(
          headers: post_headers,
          body: accept_json.to_json,
        ).to_return(status: 404)
      end

      it "returns false" do
        expect(described_class.post_json_ld(uri: object[:inbox], body: accept_json)).to eq(false)
      end
    end

    context "with a redirect" do
      before do
        url2 = "https://newexternal.com/u/angus/inbox"
        stub_request(:post, object[:inbox]).with(
          headers: post_headers,
          body: accept_json.to_json,
        ).to_return(status: 302, body: "", headers: { location: url2 })
        stub_request(:post, url2).to_return(status: 200)
      end

      it "returns false" do
        expect(described_class.post_json_ld(uri: object[:inbox], body: accept_json)).to eq(false)
      end
    end

    context "with an unsafe destination" do
      it "does not perform the request" do
        result = described_class.post_json_ld(uri: "https://127.0.0.1/inbox", body: accept_json)
        expect(result).to eq(false)
        expect(a_request(:post, "https://127.0.0.1/inbox")).not_to have_been_made
      end
    end
  end
end

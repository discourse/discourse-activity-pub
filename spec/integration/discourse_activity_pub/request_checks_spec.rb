# frozen_string_literal: true

RSpec.describe "ActivityPub request checks" do
  let!(:category) { Fabricate(:category) }
  let!(:group) { Fabricate(:discourse_activity_pub_actor_group, model: category) }
  let!(:topic) { Fabricate(:topic, category: category) }
  let!(:first_post) { Fabricate(:post, topic: topic) }
  let!(:object) { Fabricate(:discourse_activity_pub_object_note, model: first_post) }
  let!(:create_activity) { Fabricate(:discourse_activity_pub_activity_create, object: object) }
  let!(:post_body) { build_activity_json(object: group) }

  before do
    SiteSetting.activity_pub_require_signed_requests = false
    toggle_activity_pub(group.model)
  end

  context "with activity pub enabled" do
    before { SiteSetting.activity_pub_enabled = true }

    context "with login required" do
      before do
        SiteSetting.login_required = true
        setup_logging
      end

      after { teardown_logging }

      context "with an object GET" do
        before { setup_logging }
        after { teardown_logging }

        it "returns a not enabled error" do
          get_object(object)
          expect_request_error(response, "not_enabled", 403)
        end
      end

      context "with a POST to a group inbox" do
        it "accepts the activity" do
          post_to_inbox(group, body: post_body)
          expect(response.status).to eq(202)
        end
      end

      context "with a POST to the users' shared inbox" do
        before { setup_logging }
        after { teardown_logging }

        it "returns a not enabled error" do
          post_to_inbox(nil, url: DiscourseActivityPub.users_shared_inbox, body: post_body)
          expect_request_error(response, "not_enabled", 403)
        end
      end
    end
  end

  context "with an invalid content header" do
    context "with invalid Content-Type header" do
      before { setup_logging }
      after { teardown_logging }

      it "returns bad request" do
        post_to_inbox(group, headers: { "Content-Type" => "application/json" })
        expect_request_error(response, "bad_request", 400)
      end
    end

    context "with invalid Accept header" do
      before { setup_logging }
      after { teardown_logging }

      it "returns bad request" do
        get_from_outbox(group, headers: { "Accept" => "text/html" })
        expect_request_error(response, "bad_request", 400)
      end
    end

    context "with valid and invalid Accept headers" do
      it "returns the object" do
        get_object(
          object,
          headers: {
            "Accept" =>
              'application/activity+json, application/ld+json; profile="https://www.w3.org/ns/activitystreams", text/html;q=0.1',
          },
        )
        expect(response.status).to eq(200)
        expect(parsed_body).to eq(object.ap.json)
      end
    end
  end
end

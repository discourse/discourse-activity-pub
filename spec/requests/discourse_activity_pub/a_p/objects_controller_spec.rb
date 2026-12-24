# frozen_string_literal: true

RSpec.describe DiscourseActivityPub::AP::ObjectsController do
  let!(:category) { Fabricate(:category) }
  let!(:group) { Fabricate(:discourse_activity_pub_actor_group, model: category) }
  let!(:keypair) { OpenSSL::PKey::RSA.new(2048) }
  let!(:actor) do
    Fabricate(:discourse_activity_pub_actor_person, public_key: keypair.public_key.to_pem)
  end
  let!(:topic) { Fabricate(:topic, category: category) }
  let!(:first_post) { Fabricate(:post, topic: topic) }
  let!(:object) { Fabricate(:discourse_activity_pub_object_note, model: first_post) }
  let!(:create_activity) { Fabricate(:discourse_activity_pub_activity_create, object: object) }

  before do
    SiteSetting.activity_pub_require_signed_requests = false
    toggle_activity_pub(group.model)
  end

  describe "#show" do
    context "when not requested from a browser" do
      it "returns object json with addressing" do
        get_object(object)
        expect(response.status).to eq(200)
        expect(parsed_body).to eq(object.ap.json)
        expect(parsed_body["to"]).to eq([public_collection_id, group&.ap_id])
        expect(parsed_body["cc"]).to eq(nil)
      end

      context "when the published object's category is no longer public" do
        before do
          create_activity.publish!
          object.update!(content: "published restricted content")
          setup_logging
        end

        after { teardown_logging }

        it "returns not available when the category is made read restricted" do
          category.set_permissions(staff: :full)
          category.save!

          get_object(object)

          expect_request_error(response, "not_available", 401)
          expect(response.body).not_to include(object.content)
        end

        it "returns not available when the topic is moved to a private category" do
          private_category = Fabricate(:category)
          private_category.set_permissions(staff: :full)
          private_category.save!
          topic.update!(category: private_category)

          get_object(object)

          expect_request_error(response, "not_available", 401)
          expect(response.body).not_to include(object.content)
        end
      end
    end

    context "when requested from a browser" do
      let(:browser_user_agent) do
        "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/42.0.2311.135 Safari/537.36 Edg/75.10240"
      end

      it "redirects to the object's model url" do
        get_object(object, headers: { "HTTP_USER_AGENT" => browser_user_agent })
        expect(response).to redirect_to(first_post.url)
      end

      context "when object's model is trashed" do
        before { first_post.trash! }

        it "renders a 404 page" do
          get_object(object, headers: { "HTTP_USER_AGENT" => browser_user_agent })
          expect(response.status).to eq(404)
          expect(response.body).to include(I18n.t("page_not_found.title"))
        end
      end
    end

    context "when tombstoned" do
      before { object.update(ap_type: DiscourseActivityPub::AP::Object::Tombstone.type) }

      it "returns not found" do
        get_object(object)
        expect(response.status).to eq(404)
      end
    end

    context "without activity pub enabled" do
      before do
        SiteSetting.activity_pub_enabled = false
        setup_logging
      end

      after { teardown_logging }

      it "returns a not enabled error" do
        get_object(object)
        expect(response.status).to eq(404)
      end
    end
  end
end

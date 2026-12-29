# frozen_string_literal: true

RSpec.describe DiscourseActivityPub::AP::InboxesController do
  let!(:keypair) { OpenSSL::PKey::RSA.new(2048) }
  let!(:person) do
    Fabricate(:discourse_activity_pub_actor_person, public_key: keypair.public_key.to_pem)
  end
  let!(:group) { Fabricate(:discourse_activity_pub_actor_group) }

  it { expect(described_class).to be < DiscourseActivityPub::AP::ActorsController }

  describe "#create" do
    let!(:post_body) { build_activity_json(type: "Follow", object: group) }
    let!(:digest) { Digest::SHA256.base64digest(post_body.to_json) }

    def build_post_headers(opts = {})
      headers = {
        :verb => "post",
        :path => DiscourseActivityPub::URI.parse(group.inbox).path,
        "Digest" => "SHA-256=#{digest}",
      }.merge(opts[:headers] || {})

      build_headers(
        **opts.except(:headers).merge(
          object: group,
          actor: opts[:actor] || person,
          keypair: keypair,
          headers: headers,
          verb: "post",
          path: DiscourseActivityPub::URI.parse(group.inbox).path,
        ),
      )
    end

    before { toggle_activity_pub(group.model) }

    context "without signature required" do
      before { SiteSetting.activity_pub_require_signed_requests = false }

      context "with invalid activity json" do
        before { setup_logging }
        after { teardown_logging }

        it "returns a json not valid error" do
          body = post_body
          body["@context"] = "https://www.w3.org/2018/credentials/v1"
          post_to_inbox(group, body: body)
          expect_request_error(response, "json_not_valid", 422)
        end
      end

      context "with valid activity json" do
        it "enqueues json processing" do
          post_to_inbox(group, body: post_body)
          expect(response.status).to eq(202)
          expect(
            job_enqueued?(
              job: Jobs::DiscourseActivityPub::Process,
              args: {
                json: post_body,
                delivered_to: group.ap_id,
                signed_actor_ap_id: nil,
              },
            ),
          ).to eq(true)
        end

        it "rate limits requests" do
          SiteSetting.activity_pub_rate_limit_post_to_inbox_per_minute = 1
          RateLimiter.enable
          RateLimiter.clear_all_global!

          post_to_inbox(group, body: post_body)
          post_to_inbox(group, body: post_body)
          expect(response.status).to eq(429)
        end
      end
    end

    context "with signature required" do
      before { SiteSetting.activity_pub_require_signed_requests = true }

      context "without a signature" do
        before { setup_logging }
        after { teardown_logging }

        it "returns the right unauthorized error" do
          post_to_inbox(group, body: post_body)
          expect_request_error(response, "not_signed", 401)
        end
      end

      context "with a signature" do
        context "with missing signature params" do
          let(:headers) { build_post_headers(key_id: "") }

          before { setup_logging }
          after { teardown_logging }

          it "returns the right unauthorized error" do
            post_to_inbox(group, body: post_body, headers: headers)
            expect_request_error(response, "missing_signature_params", 401)
          end
        end

        context "with an unsupported algorithm" do
          let(:headers) { build_post_headers(params: { algorithm: "hmac-sha256" }) }

          before { setup_logging }
          after { teardown_logging }

          it "returns the right unauthorized error" do
            post_to_inbox(group, body: post_body, headers: headers)
            expect_request_error(response, "unsupported_signature_algorithm", 401)
          end
        end

        context "with a rsa-sha256 algorithm" do
          let(:headers) { build_post_headers(params: { algorithm: "rsa-sha256" }) }

          it "suceeds" do
            post_to_inbox(group, body: post_body, headers: headers)
            expect(response.status).to eq(202)
          end

          context "with an invalid date" do
            let(:headers) do
              build_post_headers(
                params: {
                  algorithm: "rsa-sha256",
                },
                headers: {
                  "Date" => "not a date",
                },
              )
            end

            before { setup_logging }
            after { teardown_logging }

            it "returns the right unauthorized error" do
              post_to_inbox(group, body: post_body, headers: headers)
              expect_request_error(
                response,
                "invalid_date_header",
                401,
                reason: "not RFC 2616 compliant date: \"not a date\"",
              )
            end
          end

          context "with a stale date" do
            let(:headers) do
              build_post_headers(
                params: {
                  algorithm: "rsa-sha256",
                },
                headers: {
                  "Date" => 2.days.ago.utc.httpdate,
                },
              )
            end

            before { setup_logging }
            after { teardown_logging }

            it "returns the right unauthorized error" do
              post_to_inbox(group, body: post_body, headers: headers)
              expect_request_error(response, "stale_request", 401)
            end
          end
        end

        context "with a missing Signature pseudo-param" do
          let(:headers) { build_post_headers(params: { "headers" => "(request-target) host" }) }

          before { setup_logging }
          after { teardown_logging }

          it "returns the right unauthorized error" do
            post_to_inbox(group, body: post_body, headers: headers)
            expect_request_error(response, "date_must_be_signed", 401)
          end
        end

        context "with an invalid public key" do
          let(:headers) { build_post_headers }

          before do
            person.public_key = "not a real key"
            person.save!
            setup_logging
          end

          after { teardown_logging }

          it "attempts to refresh actor and returns the right error" do
            DiscourseActivityPubActor.any_instance.expects(:refresh_remote!).once.returns(nil)
            post_to_inbox(group, body: post_body, headers: headers)
            expect_request_error(response, "signature_verification_failed", 401, id: person.ap_id)
          end

          it "succeeds if actor is refreshed with a valid public key" do
            person_ap_json = person.ap.json
            person_ap_json["publicKey"] = {
              id: signature_key_id(person),
              owner: person.ap_id,
              publicKeyPem: keypair.public_key.to_pem,
            }

            stub_request(:get, person.ap_id).to_return(
              body: person_ap_json.to_json,
              headers: {
                "Content-Type" => "application/json",
              },
              status: 200,
            )

            post_to_inbox(group, body: post_body, headers: headers)
            expect(response.status).to eq(202)
          end

          it "fails with the right error if the actor is not refreshed with a valid public key" do
            stub_request(:get, person.ap_id).to_return(body: nil, status: 400)

            post_to_inbox(group, body: post_body, headers: headers)
            expect_request_error(response, "signature_verification_failed", 401, id: person.ap_id)
          end
        end

        context "with a valid public key" do
          let(:headers) { build_post_headers }

          it "accepts the signed request" do
            post_to_inbox(group, body: post_body, headers: headers)
            expect(response.status).to eq(202)
          end

          it "enqueues the signed actor identity" do
            post_to_inbox(group, body: post_body, headers: headers)
            expect(
              job_enqueued?(
                job: Jobs::DiscourseActivityPub::Process,
                args: {
                  json: post_body,
                  delivered_to: group.ap_id,
                  signed_actor_ap_id: person.ap_id,
                },
              ),
            ).to eq(true)
          end

          context "with an announced Update from a different actor" do
            let!(:topic) { Fabricate(:topic, category: group.model) }
            let!(:remote_post) { Fabricate(:post, topic: topic, raw: "Original remote post") }
            let!(:victim) { Fabricate(:discourse_activity_pub_actor_person) }
            let!(:object_json) do
              build_object_json(
                content: "Attacker-controlled content",
                id: "https://remote.com/object/note/#{SecureRandom.hex(8)}",
              )
            end
            let!(:note) do
              Fabricate(
                :discourse_activity_pub_object_note,
                ap_id: object_json[:id],
                attributed_to: victim,
                local: false,
                model: remote_post,
              )
            end
            let!(:update_json) do
              build_activity_json(
                actor: victim,
                object: object_json,
                to: [group.ap_id],
                type: "Update",
              )
            end
            let!(:post_body) do
              build_activity_json(
                actor: person,
                cc: DiscourseActivityPub::JsonLd.public_collection_id,
                object: update_json,
                to: [group.ap_id],
                type: "Announce",
              )
            end

            before do
              toggle_activity_pub(group.model, publication_type: "full_topic")
              topic.create_activity_pub_collection!
            end

            it "does not update the federated post" do
              headers = build_post_headers
              job_args = {
                json: post_body,
                delivered_to: group.ap_id,
                signed_actor_ap_id: person.ap_id,
              }

              post_to_inbox(group, body: post_body, headers: headers)

              expect(response.status).to eq(202)
              expect(response.body).to eq("")
              expect(job_enqueued?(job: Jobs::DiscourseActivityPub::Process, args: job_args)).to eq(
                true,
              )

              Jobs::DiscourseActivityPub::Process.new.execute(job_args)

              expect(remote_post.reload.raw).to eq("Original remote post")
            end
          end

          context "with an announced Create attributed to a local actor" do
            let!(:victim) { Fabricate(:admin) }
            let!(:victim_actor) do
              Fabricate(:discourse_activity_pub_actor_person, model: victim, local: true)
            end
            let!(:forged_content) { "Attacker-controlled content #{SecureRandom.hex(8)}" }
            let!(:object_json) do
              build_object_json(
                attributed_to: victim_actor.ap_id,
                content: forged_content,
                name: "Forged topic title",
              )
            end
            let!(:create_json) do
              build_activity_json(
                actor: victim_actor.ap.json,
                object: object_json,
                to: [group.ap_id],
                type: "Create",
              )
            end
            let!(:post_body) do
              build_activity_json(
                actor: person,
                cc: DiscourseActivityPub::JsonLd.public_collection_id,
                object: create_json,
                to: [group.ap_id],
                type: "Announce",
              )
            end

            before do
              toggle_activity_pub(group.model, publication_type: "full_topic")
              Fabricate(:discourse_activity_pub_follow, follower: group, followed: person)
            end

            it "does not create a post authored by the local actor" do
              headers = build_post_headers
              job_args = {
                json: post_body,
                delivered_to: group.ap_id,
                signed_actor_ap_id: person.ap_id,
              }

              post_to_inbox(group, body: post_body, headers: headers)

              expect(response.status).to eq(202)
              expect(job_enqueued?(job: Jobs::DiscourseActivityPub::Process, args: job_args)).to eq(
                true,
              )

              Jobs::DiscourseActivityPub::Process.new.execute(job_args)

              expect(Post.find_by(raw: forged_content)).to be_nil
              expect(victim.posts.count).to eq(0)
            end
          end

          context "with an announced object attributed to a local actor" do
            let!(:victim) { Fabricate(:admin) }
            let!(:victim_actor) do
              Fabricate(:discourse_activity_pub_actor_person, model: victim, local: true)
            end
            let!(:forged_content) { "Attacker-controlled content #{SecureRandom.hex(8)}" }
            let!(:object_json) do
              build_object_json(
                attributed_to: victim_actor.ap_id,
                content: forged_content,
                name: "Forged topic title",
              )
            end
            let!(:post_body) do
              build_activity_json(
                actor: person,
                cc: DiscourseActivityPub::JsonLd.public_collection_id,
                object: object_json,
                to: [group.ap_id],
                type: "Announce",
              )
            end

            before do
              toggle_activity_pub(group.model, publication_type: "full_topic")
              Fabricate(:discourse_activity_pub_follow, follower: group, followed: person)
            end

            it "does not create a post authored by the local actor" do
              headers = build_post_headers
              job_args = {
                json: post_body,
                delivered_to: group.ap_id,
                signed_actor_ap_id: person.ap_id,
              }

              post_to_inbox(group, body: post_body, headers: headers)

              expect(response.status).to eq(202)

              Jobs::DiscourseActivityPub::Process.new.execute(job_args)

              expect(Post.find_by(raw: forged_content)).to be_nil
              expect(victim.posts.count).to eq(0)
            end
          end

          context "with a Create replying through an object attributed to a local actor" do
            let!(:victim) { Fabricate(:admin) }
            let!(:victim_actor) do
              Fabricate(:discourse_activity_pub_actor_person, model: victim, local: true)
            end
            let!(:topic) { Fabricate(:topic, category: group.model) }
            let!(:original_post) { Fabricate(:post, topic: topic) }
            let!(:original_object) do
              Fabricate(:discourse_activity_pub_object_note, model: original_post, local: true)
            end
            let!(:forged_content) { "Forged reply content #{SecureRandom.hex(8)}" }
            let!(:intermediate_json) do
              build_object_json(
                in_reply_to: original_object.ap_id,
                attributed_to: victim_actor.ap_id,
                content: forged_content,
              )
            end
            let!(:object_json) do
              build_object_json(in_reply_to: intermediate_json[:id], attributed_to: person.ap_id)
            end
            let!(:post_body) do
              build_activity_json(
                actor: person,
                object: object_json,
                to: [group.ap_id],
                type: "Create",
              )
            end

            before do
              toggle_activity_pub(group.model, publication_type: "full_topic")
              topic.create_activity_pub_collection!
              stub_object_request(intermediate_json)
            end

            it "does not create a post authored by the local actor" do
              headers = build_post_headers
              job_args = {
                json: post_body,
                delivered_to: group.ap_id,
                signed_actor_ap_id: person.ap_id,
              }

              post_to_inbox(group, body: post_body, headers: headers)

              expect(response.status).to eq(202)

              Jobs::DiscourseActivityPub::Process.new.execute(job_args)

              expect(Post.find_by(raw: forged_content)).to be_nil
              expect(victim.posts.count).to eq(0)
            end
          end

          context "with an announced Create attributed to a remote actor" do
            let!(:note_actor) { Fabricate(:discourse_activity_pub_actor_person, local: false) }
            let!(:content) { "Relayed content #{SecureRandom.hex(8)}" }
            let!(:object_json) do
              build_object_json(
                attributed_to: note_actor.ap_id,
                content: content,
                name: "Relayed topic title",
              )
            end
            let!(:create_json) do
              build_activity_json(
                actor: note_actor.ap.json,
                object: object_json,
                to: [group.ap_id],
                type: "Create",
              )
            end
            let!(:post_body) do
              build_activity_json(
                actor: person,
                cc: DiscourseActivityPub::JsonLd.public_collection_id,
                object: create_json,
                to: [group.ap_id],
                type: "Announce",
              )
            end

            before do
              toggle_activity_pub(group.model, publication_type: "full_topic")
              Fabricate(:discourse_activity_pub_follow, follower: group, followed: person)
            end

            it "creates the post authored by the remote actor" do
              headers = build_post_headers
              job_args = {
                json: post_body,
                delivered_to: group.ap_id,
                signed_actor_ap_id: person.ap_id,
              }

              post_to_inbox(group, body: post_body, headers: headers)

              expect(response.status).to eq(202)

              Jobs::DiscourseActivityPub::Process.new.execute(job_args)

              post = Post.find_by(raw: content)
              expect(post.present?).to eq(true)
              expect(post.user.activity_pub_actor).to eq(note_actor)
            end
          end

          context "with an announced Create attributed to a linked remote actor" do
            let!(:victim) { Fabricate(:admin) }
            let!(:linked_actor) { Fabricate(:discourse_activity_pub_actor_person, local: false) }
            let!(:authorization) do
              Fabricate(:discourse_activity_pub_authorization, user: victim, actor: linked_actor)
            end
            let!(:forged_content) { "Attacker-controlled content #{SecureRandom.hex(8)}" }
            let!(:object_json) do
              build_object_json(
                attributed_to: linked_actor.ap.json,
                content: forged_content,
                name: "Forged topic title",
              )
            end
            let!(:create_json) do
              build_activity_json(
                actor: linked_actor.ap.json,
                object: object_json,
                to: [group.ap_id],
                type: "Create",
              )
            end
            let!(:post_body) do
              build_activity_json(
                actor: person,
                cc: DiscourseActivityPub::JsonLd.public_collection_id,
                object: create_json,
                to: [group.ap_id],
                type: "Announce",
              )
            end

            before do
              toggle_activity_pub(group.model, publication_type: "full_topic")
              Fabricate(:discourse_activity_pub_follow, follower: group, followed: person)
            end

            it "does not create a post authored by the linked actor's local account" do
              headers = build_post_headers
              job_args = {
                json: post_body,
                delivered_to: group.ap_id,
                signed_actor_ap_id: person.ap_id,
              }

              post_to_inbox(group, body: post_body, headers: headers)

              expect(response.status).to eq(202)

              Jobs::DiscourseActivityPub::Process.new.execute(job_args)

              expect(Post.find_by(raw: forged_content)).to be_nil
              expect(victim.posts.count).to eq(0)
            end
          end

          context "with an announced object attributed to a linked remote actor" do
            let!(:victim) { Fabricate(:admin) }
            let!(:linked_actor) { Fabricate(:discourse_activity_pub_actor_person, local: false) }
            let!(:authorization) do
              Fabricate(:discourse_activity_pub_authorization, user: victim, actor: linked_actor)
            end
            let!(:forged_content) { "Attacker-controlled content #{SecureRandom.hex(8)}" }
            let!(:object_json) do
              build_object_json(
                attributed_to: linked_actor.ap.json,
                content: forged_content,
                name: "Forged topic title",
              )
            end
            let!(:post_body) do
              build_activity_json(
                actor: person,
                cc: DiscourseActivityPub::JsonLd.public_collection_id,
                object: object_json,
                to: [group.ap_id],
                type: "Announce",
              )
            end

            before do
              toggle_activity_pub(group.model, publication_type: "full_topic")
              Fabricate(:discourse_activity_pub_follow, follower: group, followed: person)
            end

            it "does not create a post authored by the linked actor's local account" do
              headers = build_post_headers
              job_args = {
                json: post_body,
                delivered_to: group.ap_id,
                signed_actor_ap_id: person.ap_id,
              }

              post_to_inbox(group, body: post_body, headers: headers)

              expect(response.status).to eq(202)

              Jobs::DiscourseActivityPub::Process.new.execute(job_args)

              expect(Post.find_by(raw: forged_content)).to be_nil
              expect(victim.posts.count).to eq(0)
            end
          end

          context "with a Create replying through an object attributed to a linked remote actor" do
            let!(:victim) { Fabricate(:admin) }
            let!(:linked_actor) { Fabricate(:discourse_activity_pub_actor_person, local: false) }
            let!(:authorization) do
              Fabricate(:discourse_activity_pub_authorization, user: victim, actor: linked_actor)
            end
            let!(:topic) { Fabricate(:topic, category: group.model) }
            let!(:original_post) { Fabricate(:post, topic: topic) }
            let!(:original_object) do
              Fabricate(:discourse_activity_pub_object_note, model: original_post, local: true)
            end
            let!(:forged_content) { "Forged reply content #{SecureRandom.hex(8)}" }
            let!(:intermediate_json) do
              build_object_json(
                in_reply_to: original_object.ap_id,
                attributed_to: linked_actor.ap.json,
                content: forged_content,
              )
            end
            let!(:object_json) do
              build_object_json(in_reply_to: intermediate_json[:id], attributed_to: person.ap_id)
            end
            let!(:post_body) do
              build_activity_json(
                actor: person,
                object: object_json,
                to: [group.ap_id],
                type: "Create",
              )
            end

            before do
              toggle_activity_pub(group.model, publication_type: "full_topic")
              topic.create_activity_pub_collection!
              stub_object_request(intermediate_json)
            end

            it "does not create a post authored by the linked actor's local account" do
              headers = build_post_headers
              job_args = {
                json: post_body,
                delivered_to: group.ap_id,
                signed_actor_ap_id: person.ap_id,
              }

              post_to_inbox(group, body: post_body, headers: headers)

              expect(response.status).to eq(202)

              Jobs::DiscourseActivityPub::Process.new.execute(job_args)

              expect(Post.find_by(raw: forged_content)).to be_nil
              expect(victim.posts.count).to eq(0)
            end
          end

          context "with a Create attributed to a linked remote actor signed by that actor" do
            let!(:victim) { Fabricate(:admin) }
            let!(:linked_actor) do
              Fabricate(
                :discourse_activity_pub_actor_person,
                local: false,
                public_key: keypair.public_key.to_pem,
              )
            end
            let!(:authorization) do
              Fabricate(:discourse_activity_pub_authorization, user: victim, actor: linked_actor)
            end
            let!(:content) { "Linked actor content #{SecureRandom.hex(8)}" }
            let!(:object_json) do
              build_object_json(
                attributed_to: linked_actor.ap.json,
                content: content,
                name: "Linked actor topic title",
              )
            end
            let!(:post_body) do
              build_activity_json(
                actor: linked_actor.ap.json,
                object: object_json,
                to: [group.ap_id],
                type: "Create",
              )
            end

            before do
              toggle_activity_pub(group.model, publication_type: "full_topic")
              Fabricate(:discourse_activity_pub_follow, follower: group, followed: linked_actor)
            end

            it "creates the post authored by the linked actor's local account" do
              headers = build_post_headers(actor: linked_actor)
              job_args = {
                json: post_body,
                delivered_to: group.ap_id,
                signed_actor_ap_id: linked_actor.ap_id,
              }

              post_to_inbox(group, body: post_body, headers: headers)

              expect(response.status).to eq(202)

              Jobs::DiscourseActivityPub::Process.new.execute(job_args)

              post = Post.find_by(raw: content)
              expect(post.present?).to eq(true)
              expect(post.user).to eq(victim)
            end
          end

          context "with an actor from an allowed domain" do
            before { SiteSetting.activity_pub_allowed_request_origins = "remote.com" }

            it "allows allowed domains" do
              actor =
                Fabricate(
                  :discourse_activity_pub_actor_person,
                  public_key: keypair.public_key.to_pem,
                  actor_domain: "remote.com",
                )
              post_to_inbox(group, body: post_body, headers: build_post_headers(actor: actor))
              expect(response.status).to eq(202)
            end

            it "blocks not allowed domains" do
              actor =
                Fabricate(
                  :discourse_activity_pub_actor_person,
                  public_key: keypair.public_key.to_pem,
                  actor_domain: "another-remote.com",
                )
              post_to_inbox(group, body: post_body, headers: build_post_headers(actor: actor))
              expect(response.status).to eq(403)
            end
          end

          context "with blocked domains" do
            before { SiteSetting.activity_pub_blocked_request_origins = "remote.com" }

            it "blocks blocked domains" do
              actor =
                Fabricate(
                  :discourse_activity_pub_actor_person,
                  public_key: keypair.public_key.to_pem,
                  actor_domain: "remote.com",
                )
              post_to_inbox(group, body: post_body, headers: build_post_headers(actor: actor))
              expect(response.status).to eq(403)
            end

            it "allows unblocked domains" do
              actor =
                Fabricate(
                  :discourse_activity_pub_actor_person,
                  public_key: keypair.public_key.to_pem,
                  actor_domain: "another-remote.com",
                )
              post_to_inbox(group, body: post_body, headers: build_post_headers(actor: actor))
              expect(response.status).to eq(202)
            end
          end
        end

        context "with a new actor" do
          let!(:new_person) { build_actor_json(public_key: keypair.public_key.to_pem) }
          let!(:headers) do
            build_post_headers(key_id: new_person[:publicKey][:id], keypair: keypair)
          end

          before do
            stub_request(:get, new_person[:id]).to_return(
              body: new_person.to_json,
              headers: {
                "Content-Type" => "application/json",
              },
              status: 200,
            )
          end

          it "succeeds and creates the actor" do
            post_to_inbox(group, body: post_body, headers: headers)
            expect(response.status).to eq(202)
            expect(DiscourseActivityPubActor.exists?(ap_id: new_person[:id])).to eq(true)
          end
        end

        context "with a keyId URL that resolves to a different actor" do
          before do
            setup_logging
            SiteSetting.activity_pub_allowed_request_origins = "remote.com"
          end

          after { teardown_logging }

          it "rejects the request" do
            key_id_actor_id = "https://remote.com/u/key-id/#{SecureRandom.hex(8)}"
            key_id = "#{key_id_actor_id}#main-key"
            actor_json = build_actor_json(public_key: keypair.public_key.to_pem)
            actor_json[:id] = "https://another-remote.com/u/attacker/#{SecureRandom.hex(8)}"
            actor_json[:inbox] = "#{actor_json[:id]}/inbox"
            actor_json[:outbox] = "#{actor_json[:id]}/outbox"
            actor_json[:publicKey][:id] = "#{actor_json[:id]}#main-key"
            actor_json[:publicKey][:owner] = actor_json[:id]

            stub_request(:get, key_id_actor_id).to_return(
              body: actor_json.to_json,
              headers: {
                "Content-Type" => "application/json",
              },
              status: 200,
            )

            headers = build_post_headers(key_id: key_id, keypair: keypair)
            post_to_inbox(group, body: post_body, headers: headers)

            expect_request_error(response, "actor_not_found_for_key", 401, key_id: key_id)
            expect(DiscourseActivityPubActor.exists?(ap_id: actor_json[:id])).to eq(false)
          end
        end

        context "with an acct keyId whose public key id does not match" do
          before { setup_logging }
          after { teardown_logging }

          it "rejects the request" do
            username = "victim-#{SecureRandom.hex(8)}"
            handle = "#{username}@remote.com"
            key_id = "acct:#{handle}"
            actor_json =
              build_actor_json(preferredUsername: username, public_key: keypair.public_key.to_pem)
            attacker_public_key_id = "https://remote.com/u/attacker/#{SecureRandom.hex(8)}#main-key"
            actor_json[:publicKey][:id] = attacker_public_key_id

            stub_request(:get, "https://remote.com/.well-known/webfinger").with(
              query: {
                "resource" => key_id,
              },
            ).to_return(
              body: {
                subject: key_id,
                links: [DiscourseActivityPub::Webfinger.activity_link(actor_json[:id])],
              }.to_json,
              headers: {
                "Content-Type" => DiscourseActivityPub::Webfinger::CONTENT_TYPE,
              },
              status: 200,
            )
            stub_request(:get, actor_json[:id]).to_return(
              body: actor_json.to_json,
              headers: {
                "Content-Type" => "application/json",
              },
              status: 200,
            )

            headers = build_post_headers(key_id: key_id, keypair: keypair)
            post_to_inbox(group, body: post_body, headers: headers)

            expect_request_error(response, "actor_not_found_for_key", 401, key_id: key_id)
            expect(DiscourseActivityPubActor.exists?(ap_id: actor_json[:id])).to eq(false)
          end
        end

        context "with an actor keyId on an allowed internal host" do
          before do
            setup_logging
            GlobalSetting.stubs(:allowed_internal_hosts).returns("127.0.0.1")
          end

          after { teardown_logging }

          it "does not fetch or store the actor" do
            private_actor_id = "http://127.0.0.1/u/#{SecureRandom.hex(8)}"
            actor_json = build_actor_json(public_key: keypair.public_key.to_pem)
            actor_json[:id] = private_actor_id
            actor_json[:inbox] = "#{private_actor_id}/inbox"
            actor_json[:outbox] = "#{private_actor_id}/outbox"
            actor_json[:publicKey][:id] = "#{private_actor_id}#main-key"
            actor_json[:publicKey][:owner] = private_actor_id

            stub_request(:get, private_actor_id).to_return(
              body: actor_json.to_json,
              headers: {
                "Content-Type" => "application/json",
              },
              status: 200,
            )

            headers = build_post_headers(key_id: actor_json[:publicKey][:id], keypair: keypair)
            post_to_inbox(group, body: post_body, headers: headers)

            expect_request_error(
              response,
              "actor_not_found_for_key",
              401,
              key_id: actor_json[:publicKey][:id],
            )
            expect(DiscourseActivityPubActor.exists?(ap_id: private_actor_id)).to eq(false)
            expect(a_request(:get, private_actor_id)).not_to have_been_made
          end
        end

        context "with an invalid digest" do
          let!(:invalid_digest) { Digest::SHA256.base64digest("invalid body") }
          let!(:headers) do
            build_post_headers(headers: { "Digest" => "SHA-256=#{invalid_digest}" })
          end

          before { setup_logging }
          after { teardown_logging }

          it "returns the right unauthorized error" do
            post_to_inbox(group, body: post_body, headers: headers)
            expect_request_error(
              response,
              "invalid_digest",
              401,
              computed: digest,
              digest: invalid_digest,
            )
          end
        end
      end
    end
  end
end

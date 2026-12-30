require "random/secure"

module Gori::MCP
  class Tools
    # Only the owner of the inherited review socket sees these identifiers. Never
    # serialize a PendingApproval, its digest, the TUI detail or any free text here.
    class HostReviews
      getter session = Random::Secure.hex(16)
      getter recent = {} of Int64 => String

      CHOICES = {"deny" => APPROVAL_DENY, "once" => APPROVAL_ONCE, "project_rules" => APPROVAL_RULES}

      def resolved(id : Int64, answer : String) : Nil
        @recent.shift if @recent.size >= 128
        @recent[id] = CHOICES.key_for?(answer) || "expired"
      end

      def clear : Nil
        @recent.clear
      end
    end

    @host_reviews : HostReviews?

    def enable_host_reviews : Nil
      @host_reviews = HostReviews.new
    end

    # Called only on the MCP worker, serialized with retries and project changes.
    # No @[Tool], JSON-RPC method, operator message or agent-provided question
    # enters this path. A decision closes the same question the TUI answers.
    def host_review(line : String) : String
      reviews = @host_reviews || return %({"error":"disabled"})
      h = JSON.parse(line).as_h? || return %({"error":"invalid"})
      case h["op"]?.try(&.as_s?)
      when "list"
        settle_approvals
        review_list(reviews)
      when "decide"
        review_decision(reviews, h)
      else
        %({"error":"invalid"})
      end
    rescue JSON::ParseException
      %({"error":"invalid"})
    end

    private def review_project : String?
      return nil unless @store
      @project_id || Digest::SHA256.hexdigest(question_key)
    end

    private def review_list(reviews : HostReviews) : String
      JSON.build do |j|
        j.object do
          j.field "version", 1
          j.field "session", reviews.session
          j.field "project", review_project
          j.field "project_slug", @project_slug
          j.field "pending" do
            j.array do
              @approvals.each_value do |a|
                next unless token = a.review_token
                j.object do
                  j.field "id", a.id
                  j.field "token", token
                  j.field "tool", a.tool
                  j.field "groups", a.groups
                  j.field "scope", a.scope
                  j.field "subject_id", a.subject_id if a.subject_id
                  j.field "expires_at", Gori.iso_micros(a.expires_at)
                  j.field "choices", HostReviews::CHOICES.select { |_, label| approval_choices(a).includes?(label) }.keys
                end
              end
            end
          end
          j.field "resolved" do
            j.array { reviews.recent.each { |id, decision| {id: id, decision: decision}.to_json(j) } }
          end
        end
      end
    end

    private def review_question(id : Int64, token : String?) : AgentQuestion?
      a = @approvals[id]? || return
      return unless token && a.review_token == token && @allow_actions && serves?(a.tool)
      q = @asked_questions[{question_key, id}]?
      q if q && q.approval && !@store.try(&.read_only?)
    end

    private def review_decision(reviews : HostReviews, h) : String
      stale = %({"error":"stale"})
      return stale unless h["session"]?.try(&.as_s?) == reviews.session
      return stale unless h["project"]?.try(&.as_s?) == review_project
      id = h["id"]?.try(&.as_i64?) || return stale
      q = review_question(id, h["token"]?.try(&.as_s?)) || return stale
      st = @store || return stale
      answer = HostReviews::CHOICES[h["decision"]?.try(&.as_s?)]?
      return %({"error":"invalid"}) unless answer && q.choices.includes?(answer)
      result = st.close_agent_question(q, AgentQuestion::OUTCOME_ANSWERED, answer, "operator", "host")
      return stale if result < 0
      return %({"error":"busy"}) if result == 0
      %({"ok":true})
    end
  end
end

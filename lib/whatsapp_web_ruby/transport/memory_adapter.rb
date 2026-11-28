# frozen_string_literal: true

require "json"
require "securerandom"

module WhatsappWebRuby
  module Transport
    # In-memory test and dry-run adapter for offline automation verification.
    class MemoryAdapter
      attr_reader :sent_messages, :presence_updates, :queries, :sessions

      def initialize
        @sent_messages = []
        @presence_updates = []
        @queries = []
        @sessions = {}
        @connected = false
        @emitter = nil
      end

      def connect(emitter)
        @emitter = emitter
        @connected = true
        emitter.emit(:connection_update, { "connection" => "open", "mode" => "memory" })
        { "status" => "open", "mode" => "memory" }
      end

      def disconnect
        @connected = false
        @emitter&.emit(:connection_update, { "connection" => "close" })
      end

      def connected?
        @connected
      end

      def send_message(jid, content, options = {})
        record = {
          id: "MSG_#{SecureRandom.hex(8).upcase}",
          jid: jid,
          content: content,
          options: options,
          timestamp: Time.now.to_i
        }
        @sent_messages << record
        { "key" => { "remoteJid" => jid, "id" => record[:id], "fromMe" => true }, "status" => "sent" }
      end

      def send_proto(jid, proto_message, options = {})
        record = {
          id: "MSG_#{SecureRandom.hex(8).upcase}",
          jid: jid,
          content: proto_message,
          proto: true,
          options: options,
          timestamp: Time.now.to_i
        }
        @sent_messages << record
        { "key" => { "remoteJid" => jid, "id" => record[:id], "fromMe" => true }, "message" => proto_message, "status" => "sent" }
      end

      def relay_message(jid, proto_message, options = {})
        send_proto(jid, proto_message, options.merge(relayed: true))
      end

      def encode_proto(proto_message)
        json = JSON.generate(proto_message)
        { "base64" => [json].pack("m0"), "byteLength" => json.bytesize }
      end

      def decode_proto(base64_payload)
        JSON.parse(base64_payload.to_s.unpack1("m0"))
      end

      def send_interactive(jid, content, options = {})
        send_message(jid, { interactive: content }, options)
      end

      def request_pairing_code(phone_number, custom_code = nil)
        normalized_custom = Utils::Jid.normalize_pairing_code(custom_code)
        code = normalized_custom || format("%04d-%04d", rand(1000..9999), rand(1000..9999))
        {
          "phoneNumber" => Utils::Jid.sanitize_whatsapp_number(phone_number),
          "code" => code,
          "custom" => !normalized_custom.nil?
        }
      end

      def send_presence_update(type, jid)
        @presence_updates << { type: type, jid: jid, timestamp: Time.now.to_i }
        true
      end

      def on_whatsapp(*phone_numbers)
        phone_numbers.flatten.map do |p|
          digits = Utils::Jid.sanitize_whatsapp_number(p)
          { "exists" => !digits.empty?, "jid" => "#{digits}@s.whatsapp.net" }
        end
      end

      def group_create(subject, participants)
        { "id" => "#{rand(10**11..10**12)}@g.us", "subject" => subject, "participants" => participants }
      end

      def group_metadata(jid)
        { "id" => jid, "subject" => "Mock Group", "participants" => [] }
      end

      def group_participants_update(jid, participants, action)
        participants.map { |p| { "jid" => p, "action" => action, "group" => jid, "status" => "200" } }
      end

      def newsletter_follow(jid) = { "status" => "followed", "jid" => jid }
      def newsletter_unfollow(jid) = { "status" => "unfollowed", "jid" => jid }
      def newsletter_mute(jid) = { "status" => "muted", "jid" => jid }
      def newsletter_unmute(jid) = { "status" => "unmuted", "jid" => jid }
      def newsletter_metadata(jid) = { "id" => jid, "name" => "Channel" }

      def query(node)
        @queries << node
        { "status" => "ok", "node" => node }
      end

      def signal_health
        {
          "healthy" => @connected,
          "engine" => "signal-wwr",
          "mode" => "memory",
          "sessionsCount" => @sessions.size
        }
      end

      def validate_session(jid)
        exists = @sessions.key?(jid.to_s)
        { "exists" => exists, "reason" => exists ? nil : "no session" }.compact
      end

      def repair_session(jid)
        @sessions.delete(jid.to_s)
        { "repaired" => true, "clearedJids" => [jid.to_s] }
      end

      def delete_session(*jids)
        list = jids.flatten.map(&:to_s)
        list.each { |j| @sessions.delete(j) }
        { "deleted" => true, "jids" => list }
      end

      def migrate_session(from_jid, to_jid)
        if @sessions.key?(from_jid.to_s)
          @sessions[to_jid.to_s] = @sessions.delete(from_jid.to_s)
          { "migrated" => 1, "skipped" => 0, "total" => 1 }
        else
          { "migrated" => 0, "skipped" => 1, "total" => 1 }
        end
      end

      def logout
        disconnect
        true
      end
    end
  end
end

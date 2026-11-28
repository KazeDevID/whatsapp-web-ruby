# frozen_string_literal: true

require "securerandom"

module WhatsappWebRuby
  module Builders
    # Unrestricted WAProto.Message builder for constructing arbitrary WhatsApp
    # protobuf payloads (polls, events, quotes, mentions, viewOnce, ephemeral,
    # interactive, template, protocol, or any custom WAProto.Message key).
    class ProtoBuilder < BaseBuilder
      attr_reader :proto_message

      def initialize(client = nil, initial_proto = {})
        super()
        @client = client
        @proto_message = initial_proto.is_a?(Hash) ? initial_proto.dup : {}
        @_raw_proto = true
      end

      def set_type(message_key, content = {})
        @proto_message[message_key.to_sym] = content
        self
      end

      def set_message(hash)
        @proto_message = deep_merge(@proto_message, hash) if hash.is_a?(Hash)
        self
      end
      alias merge set_message

      def extended_text(text_str, **extra)
        body = { text: text_str.to_s }.merge(extra)
        body[:contextInfo] = deep_merge(@_context_info || {}, body[:contextInfo] || {}) if @_context_info
        @proto_message[:extendedTextMessage] = body
        self
      end

      def poll(name:, options:, selectable_count: 0, quiz_answer: nil, hide_voter: false, allow_add_option: false)
        opts = Array(options).map { |o| { optionName: o.to_s } }
        payload = {
          name: name.to_s,
          selectableOptionsCount: quiz_answer ? 1 : selectable_count.to_i,
          options: opts,
          hideParticipantName: hide_voter,
          allowAddOption: allow_add_option
        }
        if quiz_answer
          payload[:pollType] = 1
          payload[:correctAnswer] = { optionName: quiz_answer.to_s }
          @proto_message[:pollCreationMessageV5] = payload
        elsif selectable_count.to_i == 1
          @proto_message[:pollCreationMessageV3] = payload
        else
          @proto_message[:pollCreationMessage] = payload
        end
        with_message_secret
      end

      def event(name:, description: "", start_time: Time.now.to_i + 3600, end_time: nil, location: nil, is_canceled: false)
        evt = {
          name: name.to_s,
          description: description.to_s,
          startTime: start_time.to_i,
          isCanceled: is_canceled
        }
        evt[:endTime] = end_time.to_i if end_time
        evt[:location] = location if location
        @proto_message[:eventMessage] = evt
        with_message_secret
      end

      def reaction(key:, text:)
        @proto_message[:reactionMessage] = {
          key: key,
          text: text.to_s,
          senderTimestampMs: (Time.now.to_f * 1000).to_i
        }
        self
      end

      def edit(key:, message:)
        edited = message.is_a?(String) ? { conversation: message } : message
        @proto_message[:protocolMessage] = {
          key: key,
          editedMessage: edited,
          timestampMs: (Time.now.to_f * 1000).to_i,
          type: 14 # MESSAGE_EDIT
        }
        self
      end

      def delete(key)
        @proto_message[:protocolMessage] = {
          key: key,
          type: 0 # REVOKE
        }
        self
      end

      def with_message_secret(secret = SecureRandom.random_bytes(32))
        ctx_info = @proto_message[:messageContextInfo] || {}
        ctx_info[:messageSecret] = encode_buffer(secret)
        @proto_message[:messageContextInfo] = ctx_info
        self
      end

      def binary(bytes)
        encode_buffer(bytes)
      end

      def build(jid = nil, _options = {})
        payload = deep_merge(@_extra_payload, @proto_message)

        if @_context_info && !@_context_info.empty?
          target_key = payload.keys.find { |k| k.to_s.end_with?("Message") && payload[k].is_a?(Hash) }
          if target_key
            payload[target_key] = payload[target_key].dup
            payload[target_key][:contextInfo] = deep_merge(
              payload[target_key][:contextInfo] || {},
              @_context_info
            )
          end
        end

        payload = deep_merge(payload, @_proto_overrides) unless @_proto_overrides.empty?
        payload = apply_wrapper(payload) if @_wrap_mode

        jid ? { jid: Utils::Jid.to_jid(jid), message: payload } : payload
      end

      def send(jid, options = {})
        raise ConfigurationError, "Socket client is required to send message" unless @client

        @client.send_proto(jid, build(nil, options), options)
      end

      def relay(jid, options = {})
        raise ConfigurationError, "Socket client is required to relay message" unless @client

        @client.relay_message(jid, build(nil, options), options)
      end
    end

    Proto = ProtoBuilder
  end
end

# frozen_string_literal: true

module WhatsappWebRuby
  # Core WhatsApp Multi-Device / Cloud API Socket mirroring `makeWASocket`.
  class Socket
    attr_reader :ev, :adapter, :mode, :config

    def initialize(config = {})
      @config = config.dup
      @mode = (@config[:mode] || detect_mode(@config)).to_sym
      @ev = Utils::EventEmitter.new
      @adapter = @config[:adapter] || build_adapter(@mode, @config)
      @max_retries = @config.fetch(:max_retries, 3).to_i
      @retry_base_delay = @config.fetch(:retry_base_delay, 0.5).to_f
      @sent_ids_mutex = Mutex.new
      @sent_ids = []
    end

    def sent_by_me?(msg_id)
      return false if msg_id.nil? || msg_id.to_s.empty?

      @sent_ids_mutex.synchronize { @sent_ids.include?(msg_id.to_s) }
    end

    def connect
      @adapter.connect(@ev)
      self
    end

    def connected?
      @adapter.connected?
    end

    def proto_builder(initial_proto = {})
      Builders::ProtoBuilder.new(self, initial_proto)
    end

    def send_message(jid, content, options = {})
      if content.is_a?(Builders::ProtoBuilder)
        return send_proto(jid, content.build(nil, options), options)
      end

      target_jid = Utils::Jid.to_jid(jid)
      payload = normalize_outgoing_content(content)
      res = with_retry do
        @adapter.send_message(target_jid, payload, options)
      end
      record_sent_id(res)
      res
    end

    def send_proto(jid, proto_message, options = {})
      target_jid = Utils::Jid.to_jid(jid)
      payload = proto_message.respond_to?(:build) && !proto_message.is_a?(Hash) ? proto_message.build : proto_message
      res = if @adapter.respond_to?(:send_proto)
              with_retry { @adapter.send_proto(target_jid, payload, options) }
            else
              send_message(target_jid, payload, options)
            end
      record_sent_id(res)
      res
    end

    def relay_message(jid, proto_message, options = {})
      target_jid = Utils::Jid.to_jid(jid)
      payload = proto_message.respond_to?(:build) && !proto_message.is_a?(Hash) ? proto_message.build : proto_message
      res = if @adapter.respond_to?(:relay_message)
              with_retry { @adapter.relay_message(target_jid, payload, options) }
            else
              send_proto(target_jid, payload, options)
            end
      record_sent_id(res)
      res
    end

    def encode_proto(proto_message)
      raise ConfigurationError, "encode_proto requires :bridge or :memory mode" unless @adapter.respond_to?(:encode_proto)

      payload = proto_message.respond_to?(:build) && !proto_message.is_a?(Hash) ? proto_message.build : proto_message
      @adapter.encode_proto(payload)
    end

    def decode_proto(base64_payload)
      raise ConfigurationError, "decode_proto requires :bridge or :memory mode" unless @adapter.respond_to?(:decode_proto)

      @adapter.decode_proto(base64_payload)
    end

    def send_interactive(jid, content, options = {})
      target_jid = Utils::Jid.to_jid(jid)
      res = if @adapter.respond_to?(:send_interactive)
              with_retry { @adapter.send_interactive(target_jid, content, options) }
            else
              send_message(target_jid, content, options)
            end
      record_sent_id(res)
      res
    end

    def send_cloud_api(jid, cloud_api_payload, options = {})
      target_jid = Utils::Jid.to_jid(jid)
      res = if @mode == :cloud_api
              with_retry { @adapter.send_message(target_jid, cloud_api_payload, options) }
            else
              converted = Utils::CloudApi.from_cloud_api_message(cloud_api_payload)
              send_message(target_jid, converted, options)
            end
      record_sent_id(res)
      res
    end

    def request_pairing_code(phone_number, custom_code = nil)
      clean = Utils::Jid.sanitize_whatsapp_number(phone_number)
      if clean.empty? || clean.length < 7 || clean.length > 15
        raise ValidationError, "Valid phone number (7-15 digits with country code) is required for pairing code"
      end

      code_str = custom_code&.to_s&.strip
      code_str = nil if code_str&.empty?
      if code_str && code_str.length != 8
        raise ValidationError, "Custom pairing code must be exactly 8 characters"
      end

      unless @adapter.respond_to?(:request_pairing_code)
        raise ConfigurationError, "Pairing code is only supported in :bridge or :memory mode"
      end

      if @adapter.respond_to?(:running?) && !@adapter.running?
        raise ConnectionError, "Socket is not connected. Call sock.connect before requesting a pairing code"
      end

      @adapter.request_pairing_code(clean, code_str)
    end

    def send_presence_update(type, jid)
      return false unless @adapter.respond_to?(:send_presence_update)

      @adapter.send_presence_update(type.to_s, Utils::Jid.to_jid(jid))
    end

    def on_whatsapp(*phone_numbers)
      raise ConfigurationError, "on_whatsapp requires :bridge or :memory mode" unless @adapter.respond_to?(:on_whatsapp)

      @adapter.on_whatsapp(*phone_numbers)
    end

    def group_create(subject, participants = [])
      jids = Array(participants).map { |p| Utils::Jid.to_jid(p) }
      @adapter.group_create(subject.to_s, jids)
    end

    def group_metadata(jid)
      @adapter.group_metadata(Utils::Jid.to_jid(jid))
    end

    def group_participants_update(jid, participants, action)
      jids = Array(participants).map { |p| Utils::Jid.to_jid(p) }
      @adapter.group_participants_update(Utils::Jid.to_jid(jid), jids, action.to_s)
    end

    def newsletter_follow(jid) = @adapter.newsletter_follow(jid.to_s)
    def newsletter_unfollow(jid) = @adapter.newsletter_unfollow(jid.to_s)
    def newsletter_mute(jid) = @adapter.newsletter_mute(jid.to_s)
    def newsletter_unmute(jid) = @adapter.newsletter_unmute(jid.to_s)
    def newsletter_metadata(jid) = @adapter.newsletter_metadata(jid.to_s)

    def query(node)
      raise ConfigurationError, "Direct IQ query not supported by #{@mode} adapter" unless @adapter.respond_to?(:query)

      @adapter.query(node)
    end

    def signal_health
      raise ConfigurationError, "signal_health requires :bridge or :memory mode" unless @adapter.respond_to?(:signal_health)

      @adapter.signal_health
    end

    def validate_session(jid)
      raise ConfigurationError, "validate_session requires :bridge or :memory mode" unless @adapter.respond_to?(:validate_session)

      @adapter.validate_session(Utils::Jid.to_jid(jid))
    end

    def repair_session(jid)
      raise ConfigurationError, "repair_session requires :bridge or :memory mode" unless @adapter.respond_to?(:repair_session)

      @adapter.repair_session(Utils::Jid.to_jid(jid))
    end

    def delete_session(*jids)
      raise ConfigurationError, "delete_session requires :bridge or :memory mode" unless @adapter.respond_to?(:delete_session)

      normalized = jids.flatten.map { |j| Utils::Jid.to_jid(j) }
      @adapter.delete_session(*normalized)
    end

    def migrate_session(from_jid, to_jid)
      raise ConfigurationError, "migrate_session requires :bridge or :memory mode" unless @adapter.respond_to?(:migrate_session)

      @adapter.migrate_session(Utils::Jid.to_jid(from_jid), Utils::Jid.to_jid(to_jid))
    end

    def logout
      @adapter.logout if @adapter.respond_to?(:logout)
    end

    def end_connection(_reason = nil)
      @adapter.disconnect
    end

    private

    def detect_mode(cfg)
      return :cloud_api if cfg[:phone_number_id] && cfg[:access_token]

      :bridge
    end

    def build_adapter(mode, cfg)
      case mode
      when :bridge
        Transport::BridgeAdapter.new(
          auth_folder: cfg[:auth_folder] || cfg.dig(:auth, :folder) || "./auth_info",
          node_bin: cfg[:node_bin] || "node",
          worker_path: cfg[:worker_path] || Transport::BridgeAdapter::DEFAULT_WORKER_PATH,
          timeout: cfg.fetch(:timeout, 30),
          auto_restart: cfg.fetch(:auto_restart, true),
          print_qr_in_terminal: cfg.fetch(:print_qr_in_terminal, false),
          browser: cfg[:browser]
        )
      when :cloud_api
        Transport::MetaCloudAdapter.new(
          phone_number_id: cfg[:phone_number_id],
          access_token: cfg[:access_token],
          api_version: cfg.fetch(:api_version, "v21.0"),
          max_retries: cfg.fetch(:max_retries, 3),
          timeout: cfg.fetch(:timeout, 15)
        )
      when :memory
        Transport::MemoryAdapter.new
      else
        raise ConfigurationError, "Unknown socket mode: #{mode}"
      end
    end

    def normalize_outgoing_content(content)
      if content.respond_to?(:build) && !content.is_a?(Hash)
        return content.build
      end

      if content.is_a?(Hash) && content[:messaging_product] == "whatsapp" && @mode != :cloud_api
        return Utils::CloudApi.from_cloud_api_message(content)
      end

      content
    end

    def with_retry
      attempt = 0
      loop do
        attempt += 1
        return yield
      rescue RateLimitError, TimeoutError, ConnectionError => e
        raise e if attempt > @max_retries

        delay = (e.respond_to?(:retry_after) && e.retry_after) ? e.retry_after : (@retry_base_delay * (2**(attempt - 1)))
        sleep(delay)
      end
    end

    def record_sent_id(res)
      return unless res.is_a?(Hash)

      msg_id = res.dig("key", "id") || res.dig(:key, :id) || res["id"] || res[:id]
      return if msg_id.nil? || msg_id.to_s.empty?

      @sent_ids_mutex.synchronize do
        @sent_ids << msg_id.to_s
        @sent_ids.shift while @sent_ids.size > 300
      end
    end
  end
end

module Kitchen
  module Driver
    module Azure
      # Records ARM write intent and polls accepted asynchronous operations.
      class ExportOperations
        DEFAULT_RETRY_DELAY = 10
        TERMINAL_STATES = %w{Failed Canceled Cancelled}.freeze

        class Throttled < Kitchen::UserError
          attr_reader :key

          def initialize(key, delay)
            @key = key
            super("Azure throttled #{key}. Retry this export after #{delay} seconds")
          end
        end

        def initialize(client, journal, &observe)
          @client = client
          @journal = journal
          @observe = observe
        end

        def submit(key, method, path, allow_repeat: false, **options)
          existing = record.dig("operations", key)
          return if existing && (!allow_repeat || (existing["accepted"] && !existing["failed"]))

          delay = record.fetch("operation_retry_after", {}).fetch(key, 0) - Time.now.to_i
          raise Throttled.new(key, delay) if delay > 0

          dispatched = false
          response = @client.export_request(method, path, **options) do
            remember(key, {})
            dispatched = true
          end
          headers = response.headers || {}
          url = headers["azure-asyncoperation"] || headers["location"]
          values = { "accepted" => true }
          if url
            values["async"] = !!headers["azure-asyncoperation"]
            values["url"] = @client.export_operation_url(url)
            values["poll_after"] = Time.now.to_i + retry_after(headers)
          elsif response.status != 202
            values["done"] = true
          end
          remember(key, values)
        rescue OperationError => e
          raise unless dispatched

          # An HTTP 429 explicitly rejected this write. A lost reply or timeout
          # leaves the marker in the journal because Azure may have accepted it.
          if e.status == 429
            delay = retry_after(e.headers)
            @journal.update(
              "operations" => operations_without(key),
              "operation_retry_after" => record.fetch("operation_retry_after", {}).merge(key => Time.now.to_i + delay)
            )
            raise Throttled.new(key, delay)
          end

          if e.status && e.status.between?(400, 499) && e.status != 408
            forget(key)
          end
          raise
        end

        def poll(key, accept_failure: false, deletion_confirmed: false)
          pending = record.dig("operations", key)
          return true unless pending

          if pending["failed"] && !accept_failure
            raise ExportFailed, "Azure export operation failed: #{key} (#{pending["failed"]})"
          end
          return true unless pending["url"] && !pending["done"]
          return false if pending.fetch("poll_after") > Time.now.to_i

          response = @client.export_operation(pending.fetch("url"))
          json = response.json
          empty = response.body.to_s.strip.empty?
          # Legacy journals lost the distinction between Location and
          # Azure-AsyncOperation. Only reconcile a terminal no-content reply
          # after an independent GET confirmed the deletion.
          if deletion_confirmed && !pending.key?("async") && response.status == 204 && empty
            remember(key, pending.merge("done" => true))
            return true
          end

          location = pending["async"] == false
          unless json.is_a?(Hash) || (empty && location)
            raise Kitchen::UserError, "Azure returned invalid operation status"
          end

          json ||= {}
          state = json["status"]
          state ||= json.dig("properties", "provisioningState") if location
          if !location && (!state.is_a?(String) || state.empty?)
            raise Kitchen::UserError, "Azure omitted asynchronous operation status"
          end

          @observe.call("ARM operation #{TERMINAL_STATES.include?(state) ? state : response.status}")
          if TERMINAL_STATES.include?(state)
            remember(key, pending.merge("done" => true, "failed" => state))
            raise ExportFailed, "Azure export operation failed: #{key} (#{state})" unless accept_failure

            return true
          end

          complete = response.status != 202 && (state == "Succeeded" || (state.nil? && [200, 201, 204].include?(response.status)))
          remember(key, pending.merge("done" => complete,
            "poll_after" => Time.now.to_i + retry_after(response.headers || {})))
          complete
        end

        def remember(key, value)
          save(record.fetch("operations").merge(key => value))
        end

        private

        def retry_after(headers)
          value = Integer(headers["retry-after"].to_s, 10, exception: false)
          value && value > 0 ? value : DEFAULT_RETRY_DELAY
        end

        def forget(key)
          save(operations_without(key))
        end

        def operations_without(key)
          record.fetch("operations").reject { |name, _| name == key }
        end

        def record
          @journal.record
        end

        def save(operations)
          @journal.update("operations" => operations)
        end
      end
    end
  end
end

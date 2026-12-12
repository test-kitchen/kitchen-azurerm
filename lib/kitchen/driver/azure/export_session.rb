require_relative "export_operations"

module Kitchen
  module Driver
    module Azure
      # Shared ARM reads, operation tracking and wait budget for one invocation.
      class ExportSession
        POLL_INTERVAL = 10
        TERMINAL_STATES = ExportOperations::TERMINAL_STATES

        attr_reader :operations, :timeout, :logger

        def initialize(client, journal, logger, timeout)
          @client = client
          @journal = journal
          @logger = logger
          @timeout = timeout
          @operations = ExportOperations.new(client, journal, &method(:observed))
          @deadline = monotonic + timeout
          @next_progress = monotonic
        end

        # Guest output, client exceptions and token responses can contain secrets.
        def self.error_summary(error)
          case error
          when Kitchen::UserError then error.message
          when OperationError then error.status ? "Azure request failed (HTTP #{error.status})" : "Azure request failed before confirmation"
          when TransientError then "Azure connection interrupted"
          when Interrupt then "Interrupted"
          else "Azure export failed (#{error.class})"
          end
        end

        def with_recovery_time
          deadline = @deadline
          @deadline = [deadline, monotonic + 120].max
          yield
        ensure
          @deadline = deadline
        end

        def power_action(key, id, action, target)
          current = power_state(get("#{id}/instanceView"))
          existing = record.dig("operations", key)
          return if current == target && (!existing || @operations.poll(key))

          @operations.submit(key, :post, "#{id}/#{action}", allow_repeat: true,
            query: action == "powerOff" ? { "skipShutdown" => "false" } : {})
          settle_power(key, id, target)
        end

        def settle_power(key, id, target)
          wait_for("#{key} to reach #{target}") do
            done = @operations.poll(key)
            power = power_state(get("#{id}/instanceView"))
            observed("#{key} #{power || "unknown"}")
            done && power == target
          end
        end

        def power_state(view)
          state = Array(view && view["statuses"]).filter_map { |status| status["code"] }.find do |code|
            code.start_with?("PowerState/")
          end&.split("/")&.last
          state if %w{running starting stopping stopped deallocating deallocated}.include?(state)
        end

        def get(id, **options)
          response = @client.export_request(:get, id, allow: [404], **options)
          return if response.status == 404

          resource = response.json
          unless resource.is_a?(Hash) && !resource.empty? && (!resource.key?("id") || id.casecmp?(resource["id"].to_s))
            raise Kitchen::UserError, "Azure returned an invalid resource for #{id}"
          end

          resource
        end

        def wait_for(description)
          loop do
            return if yield

            remaining = @deadline - monotonic
            raise Kitchen::UserError, "Timed out waiting for #{description}" if remaining <= 0

            if monotonic >= @next_progress
              @logger.info("Azure export #{record.fetch("id")}: waiting for #{description}")
              @next_progress = monotonic + 30
            end
            sleep [POLL_INTERVAL, remaining].min
          end
        end

        def observed(state)
          save("observed" => state) unless record["observed"] == state
        end

        def record
          @journal.record
        end

        def save(values)
          @journal.update(values)
        end

        private

        def monotonic
          Process.clock_gettime(Process::CLOCK_MONOTONIC)
        end
      end
    end
  end
end

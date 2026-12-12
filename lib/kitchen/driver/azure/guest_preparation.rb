require "base64" unless defined?(Base64)
require "digest" unless defined?(Digest)
require "shellwords" unless defined?(Shellwords)

module Kitchen
  module Driver
    module Azure
      # Prepares and generalises only the disposable VM.
      class GuestPreparation
        PREPARATION_VERSION = 1
        RUN_COMMAND = "prepare-image".freeze
        RUN_COMMAND_API = "2024-11-01".freeze

        extend Forwardable
        def_delegators :@session, :get, :record, :save, :wait_for, :observed, :power_action

        def initialize(session, config)
          @session = session
          @config = config
          @timeout = session.timeout
          @operations = session.operations
        end

        def script_digest
          @script = read_script
          Digest::SHA256.hexdigest(@script)
        end

        def proven?(resources)
          @resources = resources
          record["command_tagged"] == true && record["preparation_version"] == PREPARATION_VERSION &&
            record.fetch("operations").key?(command_id)
        end

        def prepare_copy(resources)
          @resources = resources
          if (record["generalized"] || record["prepared"] || record.fetch("operations").key?(command_id)) && !proven?(resources)
            raise ExportFailed, "Legacy guest preparation cannot be verified. Use a new Gallery version"
          end
          if record["generalized"] && !record["prepared"]
            raise ExportFailed, "Missing guest preparation result. Use a new Gallery version"
          end
          return if record["generalized"]

          save("stage" => "prepare")
          @script ||= read_script unless record.fetch("operations").key?(command_id)
          if @script && Digest::SHA256.hexdigest(@script) != record.fetch("script_digest")
            raise Kitchen::UserError, "Restore the original export_prepare_script before resuming"
          end

          unless record["prepared"]
            create_copy
            prepare_guest
          end
          @resources.assert_owned_vm!
          power_action("deallocate-copy", @resources.id(:vm), "deallocate", "deallocated")
          @resources.assert_owned_vm!
          generalize_copy
          save("generalized" => true)
        end

        private

        def read_script
          configured_path = @config[:export_prepare_script].to_s
          if configured_path.empty?
            raise Kitchen::UserError, "Set export_prepare_script to a project-owned Bash script"
          end

          path = File.expand_path(configured_path, @config[:kitchen_root] || Dir.pwd)
          unless File.file?(path) && File.readable?(path)
            raise Kitchen::UserError, "Cannot read export_prepare_script at #{path}"
          end

          script = File.binread(path)
          if script.strip.empty? || script.include?("\0") || script.bytesize > 24_000
            raise Kitchen::UserError, "export_prepare_script must be a non-empty text file of at most 24000 bytes"
          end

          script
        end

        def generalize_copy
          @operations.submit("generalize-copy", :post, "#{@resources.id(:vm)}/generalize", allow_repeat: true)
          # Generalisation has no independent resource state to poll.
          operation = record.dig("operations", "generalize-copy")
          unless operation["done"] || operation["url"]
            raise ExportFailed, "Azure did not confirm generalisation or return an operation URL. Use a new Gallery version"
          end

          wait_for("copy generalisation") { @operations.poll("generalize-copy") }
        rescue OperationError => e
          raise unless e.code == "OperationNotAllowed" && e.detail.to_s.match?(/\balready (?:been )?generali[sz]ed\b/i)

          @operations.remember("generalize-copy", { "accepted" => true, "done" => true })
        end

        def create_copy
          @resources.each_copy_resource(record.fetch("size")) { |kind, properties| @resources.ensure_resource(kind, properties) }
          wait_for("disposable VM agent") do
            view = get("#{@resources.id(:vm)}/instanceView")
            Array(view&.dig("vmAgent", "statuses")).any? { |status| status["code"] == "ProvisioningState/succeeded" }
          end
        end

        def prepare_guest
          @resources.assert_owned_vm!
          unless record.fetch("operations").key?(command_id)
            body = {
              "location" => record.fetch("location"), "tags" => @resources.tags,
              "properties" => {
                "source" => { "script" => wrapped_script },
                "asyncExecution" => true, "timeoutInSeconds" => [@timeout, 3600].min
              }
            }
            if get(command_id, api_version: RUN_COMMAND_API)
              raise ExportFailed, "A preparation command already exists on the disposable VM"
            end

            save("command_tagged" => true, "preparation_version" => PREPARATION_VERSION)
            @operations.submit(command_id, :put, command_id, body:, api_version: RUN_COMMAND_API, headers: { "If-None-Match" => "*" })
          end
          wait_for("guest preparation") do
            ready = @operations.poll(command_id)
            run = get(command_id, api_version: RUN_COMMAND_API, query: { "$expand" => "instanceView" })
            if run
              @resources.assert_owned!(run, command_id)
            end
            view = run&.dig("properties", "instanceView") || {}
            execution = view["executionState"]
            if ExportSession::TERMINAL_STATES.include?(run&.dig("properties", "provisioningState"))
              raise ExportFailed, "Azure failed to provision the guest preparation command"
            end

            observed("guest preparation #{execution}") if %w{Pending Running Succeeded Failed TimedOut Aborted}.include?(execution)
            exit_code = view["exitCode"]
            if ExportSession::TERMINAL_STATES.include?(execution) || %w{TimedOut Aborted}.include?(execution) ||
                (execution == "Succeeded" && exit_code != 0)
              safe_code = exit_code.is_a?(Integer) ? exit_code : "unknown"
              raise ExportFailed, "The preparation script failed on the disposable VM (#{execution}, exit #{safe_code})"
            end

            ready && execution == "Succeeded" && exit_code == 0
          end
          save("prepared" => true)
        end

        def wrapped_script
          <<~SCRIPT
            #!/bin/bash
            set -euo pipefail
            . /etc/os-release
            test "$ID" = ubuntu
            test "$VERSION_ID" = 22.04
            command -v cloud-init >/dev/null
            cloud-init status --wait >/dev/null
            export KITCHEN_EXPORT_BUILD_USER=#{Shellwords.escape(record.fetch("build_user"))}
            build_home=$(getent passwd "$KITCHEN_EXPORT_BUILD_USER" | cut -d: -f6)
            test -n "$build_home"
            printf '%s' '#{Base64.strict_encode64(@script)}' | base64 -d | /bin/bash -e -o pipefail
            ! getent passwd "$KITCHEN_EXPORT_BUILD_USER" >/dev/null || exit 1
            test ! -e "$build_home/.ssh/authorized_keys"
            test ! -e "$build_home/.ssh/authorized_keys2"
            test ! -e /var/lib/cloud/instance
            test ! -L /var/lib/cloud/instance
            test ! -e /var/lib/waagent/ovf-env.xml
            if test -s /etc/machine-id; then test "$(cat /etc/machine-id)" = uninitialized; fi
            if compgen -G '/etc/ssh/ssh_host_*' >/dev/null; then exit 1; fi
            sync
          SCRIPT
        end

        def command_id
          "#{@resources.id(:vm)}/runCommands/#{RUN_COMMAND}"
        end
      end
    end
  end
end

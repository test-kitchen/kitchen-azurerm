module Kitchen
  module Driver
    # Direct Azure Resource Manager access: endpoints, authentication, and the
    # handful of REST calls this driver makes.
    #
    # This replaces the +azure_mgmt_*+ and +ms_rest*+ gems, which are forks of
    # Microsoft's retired Azure SDK for Ruby.
    module Azure
      # Raised when Azure Resource Manager returns an error response.
      #
      # Replaces +MsRestAzure2::AzureOperationError+, keeping the +body+
      # accessor the driver's rescue blocks already rely on.
      #
      # Note the explicit +::StandardError+: Test Kitchen defines
      # +Kitchen::StandardError+, and this class lives inside +module Kitchen+,
      # so a bare +StandardError+ here would resolve to that instead.
      class OperationError < ::StandardError
        # The parsed error body, as returned by ARM.
        #
        # @return [Hash] typically +{"error" => {"code" => ..., "message" => ...}}+.
        attr_reader :body

        # The HTTP status code of the failing response.
        #
        # @return [Integer, nil] nil when the error was raised before a
        #   response arrived, as the token providers do.
        attr_reader :status

        # @return [Hash] response headers, using lower-case names.
        attr_reader :headers

        # @param message [String] human-readable summary.
        # @param status [Integer, nil] HTTP status code, when there was one.
        # @param body [Hash] parsed ARM error body.
        # @param headers [Hash] response headers.
        def initialize(message, status: nil, body: {}, headers: {})
          super(message)
          @status = status
          @body = body
          @headers = headers
        end

        # The Azure error code, when ARM supplied one.
        #
        # @return [String, nil] e.g. +"DeploymentActive"+.
        def code
          body.is_a?(Hash) && body["error"].is_a?(Hash) ? body.dig("error", "code") : nil
        end

        # Azure's own explanation, when ARM supplied one.
        #
        # +message+ is this class's summary of the request that failed; this
        # is what Azure said about it, which is usually the part worth showing
        # somebody.
        #
        # @return [String, nil]
        def detail
          body.is_a?(Hash) && body["error"].is_a?(Hash) ? body.dig("error", "message") : nil
        end
      end

      # A terminal export failure after which owned temporary resources may be cleaned up.
      class ExportFailed < Kitchen::UserError; end

      # Raised when a request could not be completed and is worth retrying:
      # timeouts, resets, DNS failures and the like.
      class TransientError < ::StandardError; end
    end
  end
end

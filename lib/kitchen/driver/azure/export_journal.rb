require "digest" unless defined?(Digest)
require "fileutils" unless defined?(FileUtils)
require "json" unless defined?(JSON)
require "tempfile" unless defined?(Tempfile)

module Kitchen
  module Driver
    module Azure
      # Tracks export ownership and progress independently of Kitchen VM state.
      class ExportJournal
        attr_reader :record

        def initialize(directory, scope)
          @directory = directory
          @scope = scope
        end

        def synchronize(source, destination)
          FileUtils.mkdir_p(@directory, mode: 0o700)
          lock(source) do |key|
            @path = File.join(@directory, "#{key}.json")
            @attempts = read_attempts(source)
            @destination = destination.downcase
            @record = @attempts[@destination]
            outstanding = @attempts.values.find { |attempt| attempt != record && !attempt["complete"] }
            if outstanding
              raise Kitchen::UserError, "Resume Azure export #{outstanding.fetch("id")} to #{outstanding.fetch("destination")} before requesting another version"
            end

            lock(destination) do |destination_key|
              @reservation = File.join(@directory, "#{destination_key}.reservation")
              if File.file?(@reservation) && File.read(@reservation) != source.downcase
                raise Kitchen::UserError, "Azure Gallery version already exists or is reserved by another source: #{destination}"
              end

              @source = source.downcase
              write_atomically(@reservation, @source) if record && !File.exist?(@reservation)
              yield
            end
          end
        end

        def start(values)
          raise Kitchen::UserError, "Azure export is already recorded" if record

          write_atomically(@reservation, @source)
          @record = @attempts[@destination] = values
          save
        end

        def update(values)
          record.merge!(values)
          save
        end

        private

        def read_attempts(source)
          return {} unless File.exist?(@path)

          attempts = JSON.parse(File.read(@path))
          unless attempts.is_a?(Hash) && attempts.all? { |key, attempt| valid_attempt?(source, key, attempt) }
            raise Kitchen::UserError, "Azure export journal has invalid ownership or progress. Recover the original journal"
          end

          attempts
        rescue JSON::ParserError
          raise Kitchen::UserError, "Cannot parse Azure export journal. Recover the original journal", cause: nil
        end

        def valid_attempt?(source, key, attempt)
          return false unless attempt.is_a?(Hash) && attempt["id"].to_s.match?(/\A[\w-]+\z/) &&
            attempt["destination"].to_s.downcase == key && %w{capture prepare publish cleanup}.include?(attempt["stage"]) &&
            attempt["operations"].is_a?(Hash) && attempt["resources"].is_a?(Array)

          # Legacy recovery markers with no resources cannot authorise a write.
          return true if !attempt.key?("source") && attempt["resources"].empty? && !attempt["restore"] &&
            attempt["operations"].key?("start-source") && !attempt["snapshot_ready"]

          attempt["source"].to_s.casecmp?(source) && !attempt["source_vm_id"].to_s.empty?
        end

        def lock(id)
          key = Digest::SHA256.hexdigest("#{@scope}:#{id.downcase}")
          File.open(File.join(@directory, "#{key}.lock"), File::RDWR | File::CREAT, 0o600) do |file|
            unless file.flock(File::LOCK_EX | File::LOCK_NB)
              raise Kitchen::UserError, "An Azure export is already using #{id}"
            end

            yield key
          end
        end

        def save
          write_atomically(@path, JSON.generate(@attempts))
        end

        def write_atomically(path, content)
          Tempfile.create(".export", @directory) do |file|
            file.write(content)
            file.fsync
            file.close
            File.rename(file.path, path)
          end
        end
      end
    end
  end
end

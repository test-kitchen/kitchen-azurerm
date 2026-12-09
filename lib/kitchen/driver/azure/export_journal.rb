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
            @attempts = File.file?(@path) ? JSON.parse(File.read(@path)) : {}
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
              yield
            end
          end
        end

        def start(values)
          write_atomically(@reservation, @source)
          @record = @attempts[@destination] = values
          save
        end

        def update(values)
          record.merge!(values)
          save
        end

        private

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

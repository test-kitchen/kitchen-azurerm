module Kitchen
  module Driver
    module Azure
      # Interpret the same Gallery evidence at publication and during later inspection.
      module GalleryPolicy
        module_function

        def permission(gallery)
          profile = gallery&.dig("properties", "sharingProfile")
          return unless profile.is_a?(Hash)

          mode = profile["permissions"]
          if mode == "Private"
            enabled = profile.dig("communityGalleryInfo", "communityGalleryEnabled")
            return unless [nil, false].include?(enabled) && [nil, []].include?(profile["groups"])
          end
          mode
        end

        # The ARM schema calls the override excludeFromLatest. The Gallery
        # guide also shows regionalExcludeFromLatest. Only targets without
        # an override inherit the global default.
        def excluded?(profile)
          global = profile["excludeFromLatest"]
          regions = profile.fetch("targetRegions", [])
          return unless regions.is_a?(Array)

          values = regions.flat_map do |region|
            next [nil] unless region.is_a?(Hash)

            overrides = region.slice("regionalExcludeFromLatest", "excludeFromLatest")
            overrides.empty? ? [global] : overrides.values
          end
          values << global if regions.empty?
          return false if values.include?(false)

          true if values.all?(true)
        end
      end
    end
  end
end

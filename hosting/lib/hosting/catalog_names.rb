module Hosting
  # The short names a new app's name may start with (HA-30): the launch
  # catalog's entry ids, which are their own short names
  # (HostedApps.catalog_entry in the API). Any other short name a grant
  # carries makes the name start with "app", as a grant with no catalog
  # entry does, so a catalog entry not listed here yet still deploys.
  module CatalogNames
    module_function

    SHORT_NAMES = %w[
      storybook-pet-portrait neon-synthwave-poster tiny-clay-world field-guide-plate
      glass-portfolio loud-launch-page party-rsvp-site link-in-bio-page
      pocket-to-do habit-streaks budget-jars recipe-box
      pet-runner word-garden trivia-night-host menu-bar-pet
      downloads-tidy-up photo-renamer receipt-sorter weekly-folder-digest
      birthday-time-capsule inside-joke-crossword bedtime-story-book our-story-timeline
      flashcard-coach playable-explainer math-quest typing-trainer
      meal-planner chore-wheel plant-care-tracker trip-planner-map
    ].freeze

    # The short name a new app's name starts with: the entry's when listed,
    # "app" for any other, and nil with no entry (Ids.app_name then uses
    # "app").
    def short_name(entry)
      return nil if entry.nil?
      SHORT_NAMES.include?(entry["short_name"]) ? entry["short_name"] : "app"
    end
  end
end

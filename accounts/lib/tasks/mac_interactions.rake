namespace :mac_interactions do
  desc "Print aggregate counts and active milliseconds for retained Mac interactions"
  task summary: :environment do
    puts JSON.pretty_generate(MacInteraction.summary)
  end

  desc "Print the retained events of a single Mac recording as NDJSON"
  task :trace, [:recording, :start_sequence] => :environment do |_, args|
    abort "Supply one recording UUID and at most one starting sequence." if args.extras.any?

    events = MacInteraction.trace(args[:recording], start_sequence: args[:start_sequence])
    abort "No retained events for a recording owned by exactly one account." if events.empty?

    events.each { |event| puts JSON.generate(event) }
  rescue ArgumentError, MacInteraction::TraceTooLarge => error
    abort error.message
  end
end

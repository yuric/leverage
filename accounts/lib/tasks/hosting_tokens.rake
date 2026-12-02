namespace :hosting_tokens do
  desc "Print a new hosting token key pair named by KEY_ID (infra/accounts/README.md, Hosting tokens)"
  task generate_key: :environment do
    generated = HostingToken.generate_key(ENV["KEY_ID"].to_s)
    puts "HOSTING_TOKEN_SIGNING_KEY=#{generated[:signing_key]}"
    puts "HOSTING_TOKEN_KEY_ID=#{generated[:key_id]}"
    puts "Hosting service key entry: #{JSON.generate(generated[:public_entry])}"
  rescue ArgumentError => error
    abort "KEY_ID: #{error.message}"
  end
end

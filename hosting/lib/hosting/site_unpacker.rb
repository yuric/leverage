module Hosting
  # The site unpacker: copies a static site's files from its image to the
  # sites bucket, for the deploy worker's function step (HA-13). It runs as
  # a function of its own, whose role may only read the apps' repositories
  # and write under sites/ in the bucket, so the unpacking of a layer never
  # runs with the deploy worker's rights (gate 8).
  #
  # A site has caps, checked before any file is written, so a refused site
  # leaves nothing behind: at most MAX_FILES files and MAX_SITE_BYTES in all,
  # each file at most MAX_FILE_BYTES, which the router serves itself in one
  # answer. No file is ever handed out as a link to the bucket, so every
  # byte a site sends passes the router, its concurrency and its lines
  # (gate 1).
  class SiteUnpacker
    MAX_FILES = 2_000
    MAX_SITE_BYTES = 100 * 1024 * 1024
    MAX_FILE_BYTES = Router::MAX_STATIC_BODY
    PREFIX = %r{\Asites/([a-z2-7]{12})/deploy_[a-z2-7]{26}/\z}
    DIGEST = /\A[0-9a-f]{64}\z/

    CONTENT_TYPES = {
      "html" => "text/html; charset=utf-8", "htm" => "text/html; charset=utf-8", "css" => "text/css; charset=utf-8",
      "js" => "text/javascript; charset=utf-8", "mjs" => "text/javascript; charset=utf-8",
      "json" => "application/json", "txt" => "text/plain; charset=utf-8", "svg" => "image/svg+xml",
      "png" => "image/png", "jpg" => "image/jpeg", "jpeg" => "image/jpeg", "gif" => "image/gif",
      "webp" => "image/webp", "ico" => "image/x-icon", "woff" => "font/woff", "woff2" => "font/woff2",
      "webmanifest" => "application/manifest+json", "xml" => "application/xml", "pdf" => "application/pdf"
    }.freeze

    def initialize(deps)
      @deps = deps
    end

    # event: {"app_id", "image_digest", "prefix"}. Answers {"files", "bytes"}
    # once every file is written, or {"failure" => {"code", "message"}} with
    # a deploy failure code. Safe to repeat: the same keys get the same files.
    def run(event)
      app_id, digest, prefix = event.values_at("app_id", "image_digest", "prefix")
      match = PREFIX.match(prefix.to_s)
      raise ArgumentError, "bad unpack request" unless match && match[1] == app_id && DIGEST.match?(digest.to_s)

      files = collect(app_id, digest)
      files.each do |path, bytes|
        @deps.sites.put(prefix + path, bytes, CONTENT_TYPES.fetch(File.extname(path).delete_prefix(".").downcase, "application/octet-stream"))
      end
      { "files" => files.length, "bytes" => files.values.sum(&:bytesize) }
    rescue DeployFailure => e
      { "failure" => { "code" => e.code, "message" => e.message } }
    end

    private

    def collect(app_id, digest)
      files = {}
      total = 0
      @deps.registry.site_files(app_id, digest, max_file_bytes: MAX_FILE_BYTES) do |path, bytes|
        # Dot files and folders (.git, .env, .DS_Store, ..) are never copied.
        next if path.split("/").any? { |part| part.empty? || part.start_with?(".") }
        too_large!("/site/#{path} is over #{MAX_FILE_BYTES} bytes") if bytes.bytesize > MAX_FILE_BYTES
        total -= files[path].bytesize if files.key?(path)
        files[path] = bytes
        total += bytes.bytesize
        too_large!("the site has more than #{MAX_FILES} files") if files.length > MAX_FILES
        too_large!("the site is over #{MAX_SITE_BYTES} bytes") if total > MAX_SITE_BYTES
      end
      raise DeployFailure.new("image_invalid", "the image has no files under /site/") if files.empty?
      files
    end

    def too_large!(message)
      raise DeployFailure.new("image_invalid", message)
    end
  end
end

require "aws-sdk-cloudfrontkeyvaluestore"

module Hosting
  module AwsAdapters
    # The CloudFront key value store the viewer function reads: an app's
    # name to its site's prefix, for a shared static site alone
    # (EdgeSites). Every write names the store's current ETag; a write that
    # lost a race for it is tried again with the new one.
    class Edge
      ATTEMPTS = 5
      PAGE = 50

      def initialize(client:, arn:)
        @client = client
        @arn = arn
      end

      # The key Edge#invalidate writes. No app's name holds "_", so the
      # viewer function never looks it up, and list leaves it out.
      FENCE_KEY = "_fence".freeze

      # fence: asked after each attempt's ETag is read and before its
      # write; when it answers false nothing is written and :fenced is
      # returned. A write whose ETag another write changed meanwhile fails
      # with a conflict, and the next attempt asks the fence again
      # (EdgeSites). Returns :written.
      def put(name, prefix, fence: nil)
        with_etag do |etag|
          return :fenced if fence && !fence.call
          @client.put_key(kvs_arn: @arn, key: name, value: prefix, if_match: etag)
        end
        :written
      end

      # Changes the store's ETag and no app's name, so every write still
      # in flight fails and is fenced again.
      def invalidate
        with_etag { |etag| @client.put_key(kvs_arn: @arn, key: FENCE_KEY, value: Time.now.utc.iso8601(6), if_match: etag) }
      end

      # A name that is not there is already withdrawn.
      def delete(name)
        with_etag { |etag| @client.delete_key(kvs_arn: @arn, key: name, if_match: etag) }
      rescue ::Aws::CloudFrontKeyValueStore::Errors::ResourceNotFoundException
        nil
      end

      def list
        entries = {}
        token = nil
        loop do
          page = @client.list_keys(kvs_arn: @arn, max_results: PAGE, next_token: token)
          Array(page.items).each { |item| entries[item.key] = item.value }
          token = page.next_token
          break if token.nil? || token.empty?
        end
        entries.delete(FENCE_KEY)
        entries
      end

      private

      def with_etag
        attempt = 0
        begin
          attempt += 1
          yield @client.describe_key_value_store(kvs_arn: @arn).etag
        rescue ::Aws::CloudFrontKeyValueStore::Errors::ConflictException
          retry if attempt < ATTEMPTS
          raise
        end
      end
    end
  end
end

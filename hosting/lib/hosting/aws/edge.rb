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

      def put(name, prefix)
        with_etag { |etag| @client.put_key(kvs_arn: @arn, key: name, value: prefix, if_match: etag) }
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

require "test_helper"
require_relative "rows"
require_relative "../../db/migrate/20261130000400_create_imaginarium_catalogs"

class ImaginariumCatalogMigrationTest < ActiveSupport::TestCase
  include DbRows

  test "the migration installs the same launch document as a fresh schema load" do
    launch = ImaginariumCatalog.find(1).document

    # Restore the old schema inside the test transaction.
    db.execute("DROP TABLE imaginarium_catalogs")
    ActiveRecord::Migration.suppress_messages { CreateImaginariumCatalogs.new.migrate(:up) }

    assert_equal [ 1 ], db.select_values("SELECT version FROM imaginarium_catalogs")
    assert_equal launch, ImaginariumCatalog.latest.document
  end

  test "PostgreSQL protects published revisions even from accidental owner mutations" do
    assert_rejected { db.execute("UPDATE imaginarium_catalogs SET document = document WHERE version = 1") }
    assert_rejected { db.execute("DELETE FROM imaginarium_catalogs WHERE version = 1") }
    assert_rejected { db.execute("TRUNCATE imaginarium_catalogs") }
    assert_equal 1, ImaginariumCatalog.latest.version
  end

  test "PostgreSQL enforces a unique positive revision matching the document version" do
    assert_rejected(ActiveRecord::RecordNotUnique) do
      db.execute("INSERT INTO imaginarium_catalogs (version, document) VALUES (1, '{\"version\":1}')")
    end
    assert_rejected { db.execute("INSERT INTO imaginarium_catalogs (version, document) VALUES (0, '{\"version\":0}')") }
    assert_rejected { db.execute("INSERT INTO imaginarium_catalogs (version, document) VALUES (2, '{\"version\":3}')") }
    assert_rejected { db.execute("INSERT INTO imaginarium_catalogs (version, document) VALUES (2, '{}')") }
  end
end

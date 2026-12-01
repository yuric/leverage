class CreateImaginariumCatalogs < ActiveRecord::Migration[8.1]
  def up
    create_table :imaginarium_catalogs, id: false do |table|
      table.integer :version, null: false
      table.jsonb :document, null: false
    end
    add_check_constraint :imaginarium_catalogs, "version > 0", name: "imaginarium_catalogs_positive_version"
    add_check_constraint :imaginarium_catalogs, <<~SQL.squish, name: "imaginarium_catalogs_document_version"
      jsonb_typeof(document) = 'object' AND (document -> 'version') IS NOT DISTINCT FROM to_jsonb(version)
    SQL

    execute <<~SQL
      ALTER TABLE imaginarium_catalogs ADD PRIMARY KEY (version);

      CREATE TRIGGER imaginarium_catalogs_append_only
        BEFORE UPDATE OR DELETE ON imaginarium_catalogs
        FOR EACH ROW EXECUTE FUNCTION leverage_refuse_change();

      CREATE TRIGGER imaginarium_catalogs_no_truncate
        BEFORE TRUNCATE ON imaginarium_catalogs
        FOR EACH STATEMENT EXECUTE FUNCTION leverage_refuse_change();
    SQL

    # The frozen launch snapshot also supplies db:seed on fresh schema loads.
    launch = File.read(File.expand_path("../imaginarium_catalog.json", __dir__))
    connection.exec_insert("INSERT INTO imaginarium_catalogs (version, document) VALUES (1, $1)",
      "Install launch Imaginarium catalog", [ launch ])
  end
end

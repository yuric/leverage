module Admin
  # The Plan features grid (FR-189, FR-190; docs/subscription/plan-features.md):
  # a column for No subscription and for each plan, a row for each feature,
  # and in each cell an On checkbox and, for a counted feature, its count.
  # One Save applies the whole grid or none of it, and records each changed
  # cell as feature_<feature>@<plan key> (@none for No subscription) with no
  # account and no value (FR-103).
  class SettingsController < BaseController
    NONE = "none".freeze
    WHOLE_NUMBER = /\A\d+\z/

    before_action :load_columns
    helper_method :error_field

    def show
      @cells = current_cells
    end

    def update
      input = params[:features]
      return head :bad_request unless well_formed?(input)

      @errors = {}
      @cells = current_cells
      submitted = {}
      @columns.each do |column|
        PlanFeature::CATALOG.each do |entry|
          cell = input[column[:id]]&.[](entry.key)
          next if cell.nil?

          submitted[[column[:id], entry.key]] = read_cell(column, entry, cell)
        end
      end
      return render(:show, status: :unprocessable_entity) if @errors.any?

      changed = save(submitted)
      notice = changed.zero? ? "No changes to save." : "Saved the plan features."
      redirect_to admin_settings_path, notice: notice, status: :see_other
    end

    private

    # The grid is a hash of columns, each a hash of cells, each a hash: a
    # known column or cell in any other shape refuses the whole save.
    def well_formed?(input)
      return false unless input.is_a?(ActionController::Parameters)

      @columns.all? do |column|
        cells = input[column[:id]]
        next true if cells.nil?
        next false unless cells.is_a?(ActionController::Parameters)

        PlanFeature::KEYS.all? { |key| cells[key].nil? || cells[key].is_a?(ActionController::Parameters) }
      end
    end

    def load_columns
      @columns = [{ id: NONE, key: nil, name: "No subscription", retired: false }] +
        Plan.ordered.map { |plan| { id: plan.key, key: plan.key, name: plan.name, retired: !plan.offered } }
    end

    # { [column id, feature key] => { enabled:, limit:, raw: } } as stored,
    # a feature with no row being on and unlimited.
    def current_cells
      table = PlanFeature.table
      @columns.each_with_object({}) do |column, cells|
        PlanFeature::KEYS.each do |feature|
          stored = table.dig(column[:key], feature)
          limit = stored&.max_count
          cells[[column[:id], feature]] = { enabled: stored ? stored.enabled : true, limit: limit, raw: limit.to_s }
        end
      end
    end

    # Reads one submitted cell into @cells, or names it in @errors.
    def read_cell(column, entry, cell)
      enabled = cell[:enabled].to_s == "1"
      raw = entry.counted? ? cell[:limit].to_s.strip : ""
      limit = nil
      if raw.present?
        if raw.match?(WHOLE_NUMBER) && raw.to_i.between?(1, PlanFeature::MAX_COUNT)
          limit = raw.to_i
        else
          @errors[error_field(column, entry)] =
            "#{column[:name]}, #{entry.name}: enter a whole number of at least 1, or leave it blank for unlimited"
        end
      end
      @cells[[column[:id], entry.key]] = { enabled: enabled, limit: limit, raw: raw }
    end

    # Writes each changed cell and records it, all in one transaction.
    def save(submitted)
      changed = 0
      AdminChange.authorized(@admin_session) do |actor|
        rows = PlanFeature.table
        submitted.each do |(column_id, feature), cell|
          column = @columns.find { |candidate| candidate[:id] == column_id }
          row = rows.dig(column[:key], feature) || PlanFeature.new(plan_key: column[:key], feature: feature)
          row.assign_attributes(enabled: cell[:enabled], max_count: cell[:limit])
          # A cell with no row is on and unlimited until it is saved otherwise.
          next unless row.new_record? ? (row.max_count || !row.enabled) : row.changed?

          row.save!
          AdminChange.record!(actor, nil, "feature_#{feature}@#{column_id}")
          changed += 1
        end
      end
      changed
    end

    def error_field(column, entry) = :"#{column[:id]}_#{entry.key}"
  end
end

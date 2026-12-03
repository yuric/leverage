module Admin
  # Plan feature cards (FR-189, FR-190; docs/subscription/plan-features.md).
  # One Save applies all plan changes or none of them, and records each changed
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

          key = [column[:id], entry.key]
          candidate = read_cell(column, entry, cell)
          next if cell[:original] == signature(candidate[:enabled], candidate[:raw]) && !@errors.key?(error_field(column, entry))

          @cells[key] = submitted[key] = candidate
        end
      end
      return render(:show, status: :unprocessable_entity) if @errors.any?

      changed = save(submitted)
      return render(:show, status: :conflict) if @errors.any?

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
      @columns = [{ id: NONE, key: nil, name: "No subscription", retired: false, price: "Free", interval: nil }]
      offered, retired = Plan.ordered.reverse_each.partition(&:offered?)
      (offered + retired).each do |plan|
        @columns << { id: plan.key, key: plan.key, name: plan.name, retired: !plan.offered,
          price: Plan.amount_text(plan.amount_cents, plan.currency), interval: plan.interval }
      end
    end

    # { [column id, feature key] => { enabled:, limit:, raw: } } as stored,
    # a feature with no row being on and unlimited.
    def current_cells
      table = PlanFeature.table
      @columns.each_with_object({}) do |column, cells|
        PlanFeature::KEYS.each do |feature|
          stored = table.dig(column[:key], feature)
          limit = stored&.max_count
          enabled = stored ? stored.enabled : true
          cells[[column[:id], feature]] = { enabled: enabled, limit: limit, raw: limit.to_s, original: signature(enabled, limit) }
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
      { enabled: enabled, limit: limit, raw: raw, original: cell[:original] }
    end

    def signature(enabled, limit)
      "#{enabled ? 1 : 0}:#{limit}"
    end

    # Writes each changed cell and records it, all in one transaction.
    def save(submitted)
      changed = 0
      AdminChange.authorized(@admin_session) do |actor|
        rows = PlanFeature.table
        submitted.each do |(column_id, feature), cell|
          column = @columns.find { |candidate| candidate[:id] == column_id }
          row = rows.dig(column[:key], feature) || PlanFeature.new(plan_key: column[:key], feature: feature)
          current = signature(row.new_record? || row.enabled, row.max_count)
          if cell[:original] && current != cell[:original] && current != signature(cell[:enabled], cell[:limit])
            value = (row.new_record? || row.enabled) ? (row.max_count || "On") : "Off"
            entry = PlanFeature.feature(feature)
            @errors[error_field(column, entry)] = "#{column[:name]}, #{entry.name} changed since you opened Settings. " \
              "The saved value is #{value}. Review your edit before saving again."
            cell[:original] = current
            next
          end
          row.assign_attributes(enabled: cell[:enabled], max_count: cell[:limit])
          # A cell with no row is on and unlimited until it is saved otherwise.
          next unless row.new_record? ? (row.max_count || !row.enabled) : row.changed?

          row.save!
          AdminChange.record!(actor, nil, "feature_#{feature}@#{column_id}")
          changed += 1
        end
        raise ActiveRecord::Rollback if @errors.any?
      end
      changed
    end

    def error_field(column, entry) = :"#{column[:id]}_#{entry.key}"
  end
end

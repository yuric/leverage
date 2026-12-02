namespace :leverage do
  desc "Install the three default views of each upgraded workspace once"
  task install_default_views: :environment do
    workspaces = Workspace.where(default_views_seeded_at: nil).order(:created_at, :id).pluck(:id)
    workspaces.each do |workspace_id|
      Leverage::Timers.apply_workspace(workspace_id, "install_default_views", at: Time.current)
    end
  end
end

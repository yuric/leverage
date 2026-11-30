class WorkspaceGrantsController < ActionController::API
  before_action { response.set_header("Cache-Control", "no-store") }

  def create
    grant = WorkspaceGrant.issue(bearer)
    return unauthorized unless grant
    render json: { grant: grant }, status: :created
  end

  def redeem
    identity = WorkspaceGrant.redeem(bearer)
    return unauthorized unless identity
    render json: { user: identity }
  end

  private

  def bearer
    match = /\ABearer (\S+)\z/i.match(request.authorization.to_s)
    match && match[1]
  end

  def unauthorized
    render json: { error: "A valid Leverage credential is required." }, status: :unauthorized
  end
end

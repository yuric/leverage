module V1
  module Owner
    class ImaginariumCatalogsController < ApplicationController
      include AuthenticatesOwner

      def show
        catalog = ImaginariumCatalog.latest
        raise NotFound, "No Imaginarium catalog has been published" unless catalog

        render json: catalog.document
      end
    end
  end
end

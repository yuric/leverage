module Hosting
  # The deployment the web app places' count is recounted under
  # (Store#initialize_web_places): the revision of the control function,
  # the one function that admits a new web app. Lambda gives the function
  # a new revision on every change of its code or configuration, so every
  # update of the service stack that touches it moves it on, a rollback
  # and a deploy of an earlier artifact included. A release that ignored
  # the count, run in between, is therefore caught up with before any
  # admission, whichever artifact runs afterwards; the artifact's key
  # alone would let a deploy of the same artifact again trust a count
  # that release left. Read each time it is asked, never kept: a figures
  # function stays warm across an update of the control function.
  class Generation
    attr_reader :functions, :function_name

    def initialize(functions:, function_name:)
      @functions = functions
      @function_name = function_name
    end

    def call
      @functions.revision(@function_name)
    end
  end
end

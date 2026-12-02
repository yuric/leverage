class Comment < ApplicationRecord
  scope :with_content, -> { where.not(text: nil) }
end

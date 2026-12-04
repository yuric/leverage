# Stripe cannot reattach a retired Price. A reviewed return can use an
# identical, subscription-specific inline Price. Keep that Price resolvable
# for later webhooks and receipts without changing the shared plan catalog.
class RestoredSubscriptionPrice < ApplicationRecord
  belongs_to :user

  def self.source_for(price_id)
    where(livemode: Billing.livemode?, price_id: price_id).pick(:original_price_id)
  end

  def self.definition(price)
    recurring = price&.[](:recurring)
    return unless price && price[:active] == false && price[:billing_scheme] == "per_unit" &&
      price[:product].is_a?(String) && price.product.present? && !price[:transform_quantity] &&
      %w[inclusive exclusive unspecified].include?(price[:tax_behavior]) && recurring&.[](:usage_type) == "licensed" &&
      price[:unit_amount].is_a?(Integer) && price.unit_amount.positive? &&
      (price[:unit_amount_decimal].nil? || BigDecimal(price.unit_amount_decimal) == price.unit_amount)

    { "product" => price.product, "unit_amount" => price.unit_amount, "currency" => price.currency,
      "recurring" => { "interval" => recurring.interval, "interval_count" => recurring.interval_count },
      "tax_behavior" => price.tax_behavior }
  end

  def self.fingerprint(definition)
    recurring = definition.fetch("recurring")
    values = definition.values_at("product", "unit_amount", "currency", "tax_behavior") + recurring.values_at("interval", "interval_count")
    Digest::SHA256.hexdigest(JSON.generate(values))
  end

  def self.remember!(binding, remote)
    metadata = remote[:metadata]
    original = metadata&.[](:leverage_restored_price)
    return if original.blank?
    price = remote.items.data.first&.price
    terms = definition(price)
    return unless terms && fingerprint(terms) == metadata[:leverage_restored_terms] && Plan.key_for_price(original)

    find_or_create_by!(livemode: binding.livemode, price_id: price.id) do |row|
      row.user = binding.user
      row.original_price_id = original
    end
  end
end

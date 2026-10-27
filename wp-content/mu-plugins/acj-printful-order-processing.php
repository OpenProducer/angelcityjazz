<?php
/**
 * Plugin Name: ACJ Printful Order Processing
 * Description: Ensures paid orders containing shippable (physical) items move to Processing so the Printful webhook (order_status_processing) fires. Overrides Newspack's per-product "Auto-complete orders" setting, which defaults to "yes" since Newspack 6.0.0, for non-virtual products only.
 * Version: 1.0.0
 * Updated: 2026-10-27
 * Author: OpenProducer
 *
 * Context: Newspack\WooCommerce_Products::require_order_processing (priority 10)
 * returns false for products with _newspack_autocomplete_orders = yes (or unset),
 * which makes WC_Order::payment_complete() set physical orders straight to Completed.
 * Introduced in Automattic/newspack-plugin@c4738a7f (PR #3692, released in v6.0.0).
 * This filter runs later and restores "needs processing" for shippable products.
 */

defined( 'ABSPATH' ) || exit;

add_filter(
	'woocommerce_order_item_needs_processing',
	function ( $needs_processing, $product, $order_id ) {
		if ( $product instanceof WC_Product && ! $product->is_virtual() && $product->needs_shipping() ) {
			return true;
		}
		return $needs_processing;
	},
	100,
	3
);

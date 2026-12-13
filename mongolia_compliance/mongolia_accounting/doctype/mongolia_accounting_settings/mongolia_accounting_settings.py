# Copyright (c) 2026, Anjaa and contributors
# For license information, please see license.txt

import frappe
from frappe.model.document import Document

SETTINGS = "Mongolia Accounting Settings"


# fields that belong to each optional feature: (doctype, fieldname)
FEATURE_FIELDS = {
	"enable_transit_transfers": [("Warehouse", "mn_branch"), ("Stock Entry Detail", "mn_final_warehouse")],
	"enable_import_charges": [("Landed Cost Taxes and Charges", "mn_import_charge")],
}


class MongoliaAccountingSettings(Document):
	def on_update(self):
		sync_feature_fields()
		if self.enable_transit_transfers:
			from mongolia_compliance.mongolia_accounting.transit import setup_transit_warehouse

			for company in frappe.get_all("Company", filters={"country": "Mongolia"}, pluck="name"):
				setup_transit_warehouse(company)
		if self.enable_import_charges:
			from mongolia_compliance.mongolia_accounting.landed_cost import create_import_charge_accounts

			for company in frappe.get_all(
				"Company", filters={"country": "Mongolia", "mn_chart_installed": 1}, pluck="name"
			):
				create_import_charge_accounts(company)


def sync_feature_fields():
	"""Hide the custom fields of features that are switched off."""
	for feature, fields in FEATURE_FIELDS.items():
		hidden = 0 if is_enabled(feature) else 1
		for doctype, fieldname in fields:
			name = frappe.db.get_value("Custom Field", {"dt": doctype, "fieldname": fieldname})
			if name and frappe.db.get_value("Custom Field", name, "hidden") != hidden:
				frappe.db.set_value("Custom Field", name, "hidden", hidden)
				frappe.clear_cache(doctype=doctype)


def is_enabled(fieldname: str) -> bool:
	"""Deferred features stay off until switched on here."""
	if not frappe.db.exists("DocType", SETTINGS):
		return False
	return bool(frappe.db.get_single_value(SETTINGS, fieldname))

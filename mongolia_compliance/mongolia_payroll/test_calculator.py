# Copyright (c) 2026, Anjaa and contributors
# License: GNU General Public License v3. See license.txt
"""Pure-python tests for the payroll rules; run with `bench run-tests` or plain `python -m pytest`."""

import datetime
import unittest
from io import BytesIO

from mongolia_compliance.mongolia_payroll.calculator import (
	ACCIDENT,
	PIT_2027,
	PIT_2028,
	PayrollRules,
	Slab,
	average_daily_wage,
	default_pit_slabs,
	effective_rows,
	effective_value,
	norm_working_days,
	pit_slabs_2027,
	pit_slabs_2028,
)

rules = PayrollRules()  # 792,000₮ доод хэмжээ, дээд хязгаар 7,920,000₮


class TestNDSH(unittest.TestCase):
	def test_employee_is_11_5_percent(self):
		self.assertAlmostEqual(rules.employee_total_rate, 11.5)
		self.assertEqual(rules.ndsh_employee(2_000_000), 230_000)

	def test_ceiling_is_ten_times_minimum_wage(self):
		self.assertEqual(rules.ndsh_ceiling, 7_920_000)
		self.assertEqual(rules.ndsh_base(10_000_000), 7_920_000)
		self.assertAlmostEqual(rules.ndsh_employee(10_000_000), 7_920_000 * 0.115)

	def test_employer_depends_on_risk_class(self):
		self.assertEqual(rules.ndsh_employer(1_000_000), 125_000)  # I зэрэг, 12.5%
		self.assertEqual(rules.ndsh_employer(1_000_000, accident_rate=2.5), 145_000)  # III зэрэг, 14.5%
		self.assertEqual(rules.employer_rates_for(1.5)[ACCIDENT], 1.5)


class TestPIT(unittest.TestCase):
	def test_progressive_slabs(self):
		self.assertEqual(rules.pit_before_credit(5_000_000), 500_000)
		# 6 сая x 10% + 4 сая x 15%
		self.assertEqual(rules.pit_before_credit(10_000_000), 600_000 + 600_000)
		# 6 x 10% + 6 x 15% + 3 x 20%
		self.assertEqual(rules.pit_before_credit(15_000_000), 600_000 + 900_000 + 600_000)

	def test_credit_slabs(self):
		self.assertEqual(rules.pit_credit(500_000), 20_000)
		self.assertEqual(rules.pit_credit(800_000), 18_000)
		self.assertEqual(rules.pit_credit(2_600_000), 10_000)
		self.assertEqual(rules.pit_credit(3_000_001), 0)
		self.assertEqual(rules.pit_credit(0), 0)

	def test_withholding_after_ndsh_and_credit(self):
		wage = 1_000_000
		ndsh = rules.ndsh_employee(wage)  # 115,000
		# (1,000,000 - 115,000) x 10% - 18,000
		self.assertEqual(rules.pit(wage, ndsh), 88_500 - 18_000)

	def test_never_negative(self):
		self.assertEqual(rules.pit(100_000, 11_500), 0)


class Row:
	def __init__(self, effective_from, slab):
		self.effective_from = effective_from
		self.slab = slab


class TestDateEffective(unittest.TestCase):
	rows = (
		[Row(None, s) for s in default_pit_slabs()]
		+ [Row(PIT_2027, s) for s in pit_slabs_2027()]
		+ [Row(PIT_2028, s) for s in pit_slabs_2028()]
	)

	def slabs_on(self, date):
		return [r.slab for r in effective_rows(self.rows, date)]

	def test_picks_version_in_force(self):
		self.assertEqual(self.slabs_on(datetime.date(2026, 12, 31)), default_pit_slabs())
		self.assertEqual(self.slabs_on(PIT_2027), pit_slabs_2027())
		self.assertEqual(self.slabs_on(datetime.date(2027, 6, 1)), pit_slabs_2027())
		self.assertEqual(self.slabs_on(datetime.date(2028, 3, 1)), pit_slabs_2028())

	def test_dated_rows_only(self):
		rows = [Row(PIT_2027, Slab(0, 0, 0))]
		# before the first version the earliest version still applies
		self.assertEqual(len(effective_rows(rows, datetime.date(2026, 1, 1))), 1)
		self.assertEqual(effective_rows([], PIT_2027), [])

	def test_effective_value(self):
		changes = [
			(PIT_2027, "employer_unemployment_rate", None, 0.6),
			(PIT_2027, "accident_rate", "I зэрэг", 0.3),
		]
		dec_2026 = datetime.date(2026, 12, 1)
		self.assertEqual(effective_value(changes, "employer_unemployment_rate", dec_2026, 0.5), 0.5)
		self.assertEqual(effective_value(changes, "employer_unemployment_rate", PIT_2027, 0.5), 0.6)
		self.assertEqual(effective_value(changes, "accident_rate", PIT_2027, 0.5, "I зэрэг"), 0.3)
		self.assertEqual(effective_value(changes, "accident_rate", PIT_2027, 1.5, "II зэрэг"), 1.5)


class TestPIT2027(unittest.TestCase):
	rules = PayrollRules(pit_slabs=pit_slabs_2027(), pit_credit_slabs=[])

	def test_zero_band_and_no_credit(self):
		self.assertEqual(self.rules.pit(792_000 + 103_500, 103_500), 0)
		wage = 2_000_000
		ndsh = self.rules.ndsh_employee(wage)  # 230,000
		# (2,000,000 - 230,000 - 792,000) x 10%
		self.assertEqual(self.rules.pit(wage, ndsh), 97_800)

	def test_top_bands(self):
		# 9,208,000 x 10% + 5,000,000 x 15% + 4,000,000 x 20%
		self.assertEqual(self.rules.pit_before_credit(19_000_000), 920_800 + 750_000 + 800_000)

	def test_2028_one_percent_band(self):
		rules = PayrollRules(pit_slabs=pit_slabs_2028(), pit_credit_slabs=[])
		# (2,000,000 - 792,000) x 1% + 1,000,000 x 10%
		self.assertEqual(rules.pit_before_credit(3_000_000), 12_080 + 100_000)

	def test_employer_2027_totals(self):
		for accident, total in ((0.3, 12.4), (1.2, 13.3), (2.2, 14.3)):
			rules = PayrollRules()
			rules.employer_rates["unemployment"] = 0.6
			self.assertAlmostEqual(rules.ndsh_employer(1_000_000, accident), total * 10_000)


class TestLabourLaw(unittest.TestCase):
	def test_overtime_and_holiday_pay(self):
		# 22 ажлын өдөр x 8 цаг = 176 цаг, 1,760,000₮ -> 10,000₮/цаг
		self.assertEqual(rules.hourly_rate(1_760_000, 22), 10_000)
		self.assertEqual(rules.overtime_pay(1_760_000, 22, 4), 60_000)
		self.assertEqual(rules.holiday_pay(1_760_000, 22, 8), 160_000)

	def test_vacation_pay(self):
		daily = average_daily_wage(24_000_000, 240)
		self.assertEqual(daily, 100_000)
		self.assertEqual(rules.vacation_pay(daily, 15), 1_500_000)
		self.assertEqual(average_daily_wage(1000, 0), 0)

	def test_norm_working_days(self):
		# 2026 оны 10-р сар: 22 ажлын өдөр (Даваа-Баасан)
		self.assertEqual(norm_working_days(datetime.date(2026, 10, 1)), 22)
		off_days = [datetime.date(2026, 10, d) for d in (3, 4, 10, 11, 17, 18, 24, 25, 31)]
		self.assertEqual(norm_working_days(datetime.date(2026, 10, 15), off_days), 22)


class TestExcel(unittest.TestCase):
	def test_layout(self):
		from openpyxl import load_workbook

		from mongolia_compliance.mongolia_payroll.excel import build_workbook

		columns = [
			{"fieldname": "last_name", "label": "Овог", "fieldtype": "Data"},
			{"fieldname": "base", "label": "Шимтгэл ногдуулах орлого", "fieldtype": "Currency"},
		]
		rows = [{"last_name": "Бат", "base": 1_000_000}, {"last_name": "Нийт", "base": 1_000_000, "bold": 1}]
		content = build_workbook("НД-8", [("Ажил олгогч", "Тест ХХК")], columns, rows)
		ws = load_workbook(BytesIO(content)).active
		self.assertEqual(ws["A1"].value, "НД-8")
		self.assertEqual(ws["B2"].value, "Тест ХХК")
		self.assertEqual([c.value for c in ws[4]], ["Овог", "Шимтгэл ногдуулах орлого"])
		self.assertEqual(ws["B5"].value, 1_000_000)
		self.assertTrue(ws["A6"].font.bold)

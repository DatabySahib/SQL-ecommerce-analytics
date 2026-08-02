#!/usr/bin/env python3
"""
Convert the Online Retail II workbook into a single UTF-8 CSV ready for
PostgreSQL's COPY command.

This is the ONE non-SQL step in the project: PostgreSQL cannot read .xlsx
natively, so the workbook is flattened to CSV. No cleaning, filtering or
deduplication happens here -- every source row is emitted verbatim, plus two
lineage columns. All data quality logic lives in schema/02_clean_views.sql so
that it is auditable in SQL.

Emitted columns:
    invoice, stock_code, description, quantity, invoice_date, price,
    customer_id, country, source_sheet, source_row_id

Usage:
    python scripts/xlsx_to_csv.py \
        --input  data/online_retail_II.xlsx \
        --output data/online_retail_II.csv
"""

from __future__ import annotations

import argparse
import csv
import sys
from datetime import datetime
from pathlib import Path

try:
    import openpyxl
except ImportError:  # pragma: no cover
    sys.exit("openpyxl is required:  pip install openpyxl")


EXPECTED_HEADER = (
    "Invoice",
    "StockCode",
    "Description",
    "Quantity",
    "InvoiceDate",
    "Price",
    "Customer ID",
    "Country",
)

OUTPUT_HEADER = (
    "invoice",
    "stock_code",
    "description",
    "quantity",
    "invoice_date",
    "price",
    "customer_id",
    "country",
    "source_sheet",
    "source_row_id",
)


def normalise(value: object) -> str:
    """Render a cell as the text PostgreSQL should receive.

    NULL is represented as the empty string, which pairs with
    `COPY ... (FORMAT csv, NULL '')` on the load side.
    """
    if value is None:
        return ""
    if isinstance(value, datetime):
        # ISO-8601 without timezone -> maps cleanly onto `timestamp`.
        return value.strftime("%Y-%m-%d %H:%M:%S")
    if isinstance(value, float) and value.is_integer():
        # openpyxl surfaces whole numbers as floats (13085.0); keep them tidy
        # so `Customer ID` lands in an integer column without a cast error.
        return str(int(value))
    return str(value).strip()


def convert(input_path: Path, output_path: Path) -> int:
    workbook = openpyxl.load_workbook(input_path, read_only=True, data_only=True)
    output_path.parent.mkdir(parents=True, exist_ok=True)

    total = 0
    with output_path.open("w", newline="", encoding="utf-8") as handle:
        writer = csv.writer(handle, lineterminator="\n")
        writer.writerow(OUTPUT_HEADER)

        for sheet in workbook.worksheets:
            rows = sheet.iter_rows(values_only=True)

            header = tuple(str(c).strip() if c is not None else "" for c in next(rows)[:8])
            if header != EXPECTED_HEADER:
                sys.exit(
                    f"Unexpected header on sheet {sheet.title!r}.\n"
                    f"  expected: {EXPECTED_HEADER}\n"
                    f"  found:    {header}"
                )

            sheet_rows = 0
            for row in rows:
                # Trailing blank rows appear in both sheets; skip them.
                if row[0] is None:
                    continue
                sheet_rows += 1
                writer.writerow(
                    [normalise(v) for v in row[:8]] + [sheet.title, sheet_rows]
                )

            total += sheet_rows
            print(f"  {sheet.title:<16} {sheet_rows:>9,} rows", file=sys.stderr)

    workbook.close()
    return total


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--input",
        default="data/online_retail_II.xlsx",
        type=Path,
        help="path to online_retail_II.xlsx",
    )
    parser.add_argument(
        "--output",
        default="data/online_retail_II.csv",
        type=Path,
        help="destination CSV path",
    )
    args = parser.parse_args()

    if not args.input.exists():
        sys.exit(f"Input workbook not found: {args.input}")

    print(f"Reading {args.input} ...", file=sys.stderr)
    total = convert(args.input, args.output)
    size_mb = args.output.stat().st_size / 1024 / 1024
    print(
        f"Wrote {total:,} rows to {args.output} ({size_mb:.1f} MB)",
        file=sys.stderr,
    )


if __name__ == "__main__":
    main()

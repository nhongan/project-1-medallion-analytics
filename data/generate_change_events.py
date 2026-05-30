"""
Generate synthetic customer change events to make SCD2 meaningful.

Without change events, Silver dim_customer degenerates into SCD1 (one row
per customer, no history tracked). These ~35 customers each receive 1-2
realistic changes — segment upgrades/downgrades or country reclassifications —
spread across 2015-2024, so dim_customer_history tells a real analytical story.

Output: data/raw/customer_changes.csv
Columns: CustomerID, new_Segment, new_Country, effective_date
"""

import random
from pathlib import Path

import pandas as pd

SEED         = 42       # fixed seed → reproducible CSV; re-run = same file
N_CUSTOMERS  = 35       # ~17.5 % of 200, realistic churn volume
SEGMENTS     = ["Consumer", "Corporate", "Small Business"]
COUNTRIES    = ["Indonesia", "Malaysia", "Singapore", "Thailand"]
DATE_START   = pd.Timestamp("2015-06-01")
DATE_END     = pd.Timestamp("2024-06-30")
MIN_GAP_DAYS = 365      # minimum days between two events for the same customer


def pick_different(current: str, options: list[str]) -> str:
    return random.choice([o for o in options if o != current])


def rand_date(start: pd.Timestamp, end: pd.Timestamp) -> pd.Timestamp:
    return start + pd.Timedelta(days=random.randint(0, (end - start).days))


def main() -> None:
    random.seed(SEED)

    customers = pd.read_excel(
        Path(__file__).parent / "raw" / "Customers.xlsx"
    )[["CustomerID", "Segment", "Country"]]

    chosen_ids = sorted(random.sample(list(customers["CustomerID"]), N_CUSTOMERS))

    rows = []
    for cid in chosen_ids:
        r       = customers[customers["CustomerID"] == cid].iloc[0]
        seg     = r["Segment"]
        country = r["Country"]

        # 40 % of chosen customers get a second change event
        n_events = 2 if random.random() < 0.4 else 1

        # ── Event 1 ──────────────────────────────────────────────────────────
        kind     = random.choice(["segment", "country", "both"])
        new_seg  = pick_different(seg, SEGMENTS)     if kind in ("segment", "both") else seg
        new_ctry = pick_different(country, COUNTRIES) if kind in ("country", "both") else country

        d1 = rand_date(DATE_START, pd.Timestamp("2021-12-31"))
        rows.append({"CustomerID": cid, "new_Segment": new_seg,
                     "new_Country": new_ctry, "effective_date": d1.date()})

        # ── Event 2 (if applicable) ───────────────────────────────────────────
        if n_events == 2:
            d2_start = d1 + pd.Timedelta(days=MIN_GAP_DAYS)
            if d2_start <= DATE_END:
                kind2    = random.choice(["segment", "country", "both"])
                new_seg2 = pick_different(new_seg, SEGMENTS)    if kind2 in ("segment", "both") else new_seg
                new_ctry2= pick_different(new_ctry, COUNTRIES)  if kind2 in ("country", "both") else new_ctry
                d2 = rand_date(d2_start, DATE_END)
                rows.append({"CustomerID": cid, "new_Segment": new_seg2,
                             "new_Country": new_ctry2, "effective_date": d2.date()})

    out = (
        pd.DataFrame(rows)
        .sort_values(["CustomerID", "effective_date"])
        .reset_index(drop=True)
    )

    out_path = Path(__file__).parent / "raw" / "customer_changes.csv"
    out.to_csv(out_path, index=False)

    print(f"Generated {len(out)} change events across {out['CustomerID'].nunique()} customers")
    print(f"Saved → {out_path}\n")
    print(out.to_string(index=False))


if __name__ == "__main__":
    main()

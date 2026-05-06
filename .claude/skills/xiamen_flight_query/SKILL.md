---
name: xiamen_flight_query
description: Query round trip flights from xiamenair.com using playwright-cli. Enter parameters like origin, destination, departure date, and return date to get price and itinerary results.
allowed-tools: Bash(playwright-cli:*) Bash(grep:*) Bash(sleep:*) Bash(ls:*) Read
---

# Xiamen Airlines Flight Query

Search for round trip flights on xiamenair.com and extract price and itinerary details.

## Usage

Invoke with origin, destination, departure date, and return date (dates in yyyy-MM-dd format):

> Search round trip from Los Angeles to Hangzhou, departure 2026-09-01, return 2026-09-18.

## Process

### Step 1: Open xiamenair.com

```bash
playwright-cli open --headed --persistent https://www.xiamenair.com
```

The page redirects to `https://www.xiamenair.com/en-us/` (English US version).

### Step 2: Fill the booking form

The form is in the "Book flight" tab with "Round Trip" pre-selected.

**Fill "From" city:**
```bash
playwright-cli fill <from-textbox-ref> "<city name>"
# Wait for autocomplete dropdown, then snapshot to find the option ref
playwright-cli click <option-ref>
```

**Fill "To" city:**
```bash
playwright-cli fill <to-textbox-ref> "<city name>"
playwright-cli click <option-ref>
```

### Step 3: Select dates using the date picker

The date inputs use `yyyy-MM-dd` placeholder but are hidden. Do NOT use JS to inject values — the form validation ignores them.

Instead, click the departure date textbox to open the date picker popover, then click the correct day cell in the calendar:

```bash
# Click departure date field to open calendar
playwright-cli click <departure-textbox-ref>

# Snapshot to find the calendar tooltip and cell refs
# September calendar has heading "2026 September"
# Click the correct day cell, e.g. "1" in September:
playwright-cli click <cell-ref>
```

The date picker shows two month calendars (August and September by default). Find cells under the correct month heading. After clicking the departure day, the return date field auto-activates — click the return day cell while the calendar is still open.

**Important:** After selecting the departure date, a dialog may appear saying "No departure date selected" if the click didn't register properly. Press Escape to dismiss it and retry.

### Step 4: Submit search

```bash
playwright-cli click <search-button-ref>
# Wait for navigation to int-et.xiamenair.com/flights/results
```

### Step 5: Read the price matrix

The results page shows a date grid with prices. Each cell is labeled like `Departure YYYY-MM-DDReturn YYYY-MM-DD`. Scan for the requested dates:

- If the cell shows `"--"`: no flights for that date pair
- If the cell shows `USD <amount>`: flights available at that price

If the exact return date has no flights, note the closest available dates and their prices.

### Step 6: Click a date pair to see flight details

Click the cell with a price to expand flight itinerary options:

```bash
playwright-cli click <cell-ref>
```

The expanded panel shows:
- **Flight numbers** (e.g. MF830, MF8591)
- **Aircraft types** (e.g. Boeing 787-9, Boeing 737-800)
- **Times**: departure, arrival, transfer duration
- **Route**: origin → transfer airport(s) → destination
- **Total duration** (e.g. 20h 15m)
- **Price** in USD (round trip, incl. taxes & fees)
- **Meals** and **baggage** allowance

All flights from LAX to HGH connect through Xiamen (XMN). Typical options vary by transfer duration (3h to 15h+).

### Step 7: Present results

Format the output as a table:

```markdown
## Results: <Origin> → <Destination> Round Trip

### Requested dates: <Dep → Ret>
Status: flights available / no flights available

### Closest alternatives (if needed)
| Return Date | Price (Round Trip) |
|---|---|
| ... | USD xxx |

### Best Flight Option (<Dep> → <Closest Ret>, USD xxx)

**Outbound — Total: Xh XXm**
| Segment | Flight | Aircraft | Route | Time |
|---|---|---|---|---|
| ... | ... | ... | ... | ... |
```

## Key refs on xiamenair.com homepage

| Element | How to find |
|---|---|
| From textbox | `getByLabel('FromEnter a departure city')` |
| To textbox | `getByLabel('ToEnter a departure city')` |
| Departure date textbox | `getByLabel('Departure dateinput a date')` |
| Return date textbox | `getByLabel('Return dateinput a date')` |
| Search button | `getByRole('button', { name: 'search flight' })` |
| Calendar cells | `getByRole('cell', { name: '<day>' })` — use `.nth()` to distinguish August (nth 0/1) from September (nth 2/3) |

## Common issues

1. **Date fields hidden**: The `<input>` elements exist but are rendered invisible. The visible date picker is a custom popover. Always click the textbox to open the popover, then click calendar cells.

2. **"No departure date selected" dialog**: After clicking a calendar date, a modal dialog may block interactions. Press Escape to dismiss, then retry.

3. **Page overlays**: The language/site selector or a cookie dialog may cover the form. Click the close button or press Escape.

4. **Autocomplete dropdown**: After typing a city name, wait for the dropdown listbox to appear before clicking the option. The text in the textbox may not update until after selection.

5. **Refs expire**: Page interactions (dropdown, calendar, navigation) regenerate DOM elements. Always take a fresh snapshot before clicking refs.

## Dependencies

Requires playwright-cli to be installed (`npx playwright-cli` or global `playwright-cli`).

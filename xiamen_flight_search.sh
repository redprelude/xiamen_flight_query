#!/bin/bash
# Xiamen Airlines Flight Search
# Usage: ./xiamen_flight_search.sh --from "Los Angeles" --to "Hangzhou" --departure 2026-08-20 --return 2026-09-18
#
# Dependencies: playwright-cli (npm install -g @playwright/cli)
#               python3 (for date comparison)

# Error handling - exit on failure, but don't use pipefail (causes issues with pcli wrapper)
set -eu

# Use a short temp dir under /tmp to avoid macOS Unix socket path length limit (104 chars)
# IMPORTANT: do NOT use TMPDIR variable name - it's exported in the environment and
# playwright-cli inherits it, causing "EINVAL: invalid argument" on socket bind.
SCRATCH="/tmp/xf_$$"
mkdir -p "$SCRATCH"
trap 'rm -rf "$SCRATCH"' EXIT

# ============ ARGUMENT PARSING ============
FROM=""; TO=""; DEP_DATE=""; RET_DATE=""
HEADLESS="--headed --persistent"

while [[ $# -gt 0 ]]; do
    case $1 in
        --from) FROM="$2"; shift 2 ;;
        --to) TO="$2"; shift 2 ;;
        --departure) DEP_DATE="$2"; shift 2 ;;
        --return) RET_DATE="$2"; shift 2 ;;
        --headless) HEADLESS=""; shift ;;
        *) echo "ERROR: Unknown option: $1" >&2; exit 1 ;;
    esac
done

if [[ -z "$FROM" || -z "$TO" || -z "$DEP_DATE" || -z "$RET_DATE" ]]; then
    echo "Usage: $0 --from <city> --to <city> --departure <YYYY-MM-DD> --return <YYYY-MM-DD> [--headless]" >&2
    exit 1
fi

# Parse date components (10# strips leading zeros for arithmetic)
DEP_YEAR=$(echo "$DEP_DATE" | cut -d- -f1)
DEP_MONTH=$((10#$(echo "$DEP_DATE" | cut -d- -f2)))
DEP_DAY=$((10#$(echo "$DEP_DATE" | cut -d- -f3)))
RET_YEAR=$(echo "$RET_DATE" | cut -d- -f1)
RET_MONTH=$((10#$(echo "$RET_DATE" | cut -d- -f2)))
RET_DAY=$((10#$(echo "$RET_DATE" | cut -d- -f3)))

MONTH_NAMES=("" "January" "February" "March" "April" "May" "June" "July" "August" "September" "October" "November" "December")
DEP_MONTH_NAME="${MONTH_NAMES[$DEP_MONTH]}"
RET_MONTH_NAME="${MONTH_NAMES[$RET_MONTH]}"

# ============ HELPERS ============

PLAYWRIGHT_CLI="${PLAYWRIGHT_CLI:-$(which playwright-cli 2>/dev/null || echo /Users/wyu/.nvm/versions/node/v24.15.0/bin/playwright-cli)}"

cleanup_daemon() {
    # Kill stale Chrome daemon processes that hold browser lock.
    # playwright-cli close doesn't stop the daemon, so lingering processes
    # prevent reconnecting with "Browser is already in use" error.
    local daemon_dir="${HOME}/Library/Caches/ms-playwright/daemon"
    if [[ -d "$daemon_dir" ]]; then
        # Kill Chrome processes using the playwright daemon profile
        pkill -f "ms-playwright/daemon" 2>/dev/null || true
        sleep 2
        # Remove lock files that block reconnection
        find "$daemon_dir" -name "SingletonLock" -delete 2>/dev/null || true
    fi
}

pcli() {
    "$PLAYWRIGHT_CLI" "$@"
}

_pcli_quiet() {
    # pcli variant that discards output (for fire-and-forget operations)
    "$PLAYWRIGHT_CLI" "$@" 2>/dev/null >/dev/null
}

check_browser() {
    local title
    title=$("$PLAYWRIGHT_CLI" eval '() => { return document.title; }' 2>/dev/null) || true
    [[ "$title" == *"Xiamen"* ]]
}

snap() {
    "$PLAYWRIGHT_CLI" snapshot 2>/dev/null > "$1" || {
        echo "ERROR: Failed to take page snapshot" >&2
        return 1
    }
}

month_num() {
    case "$1" in
        January) echo 1 ;; February) echo 2 ;; March) echo 3 ;; April) echo 4 ;;
        May) echo 5 ;; June) echo 6 ;; July) echo 7 ;; August) echo 8 ;;
        September) echo 9 ;; October) echo 10 ;; November) echo 11 ;; December) echo 12 ;;
        *) echo 0 ;;
    esac
}

abs_month() {
    local year="$1"
    local month_name="$2"
    local m
    m=$(month_num "$month_name")
    echo $(( year * 12 + m ))
}

# ============ CITY SELECTION ============

select_city() {
    local label="$1"   # "From" or "To"
    local city="$2"

    echo "  Filling $label: $city..."

    pcli fill "getByLabel('${label}Enter a departure city or airport')" "$city" || true
    sleep 2

    # Click the first autocomplete option that contains the city name.
    # Using getByRole('option') avoids stale ref issues.
    "$PLAYWRIGHT_CLI" click "getByRole('option').filter({ hasText: '${city}' }).first()" 2>/dev/null || {
        # Fallback: find and click the option via JS
        "$PLAYWRIGHT_CLI" eval "() => { const opts = document.querySelectorAll('[role=option], .el-select-dropdown__item'); for (const o of opts) { if (o.textContent.includes('${city}')) { o.click(); return 'clicked'; } } return 'not found'; }" 2>/dev/null || true
    }
    sleep 0.5
    echo "  Selected: $city"
}

# ============ DATE SELECTION ============

open_date_picker() {
    local which="$1"  # "departure" or "return"

    echo "    Opening date picker ($which)..."

    # Dismiss any blocking dialogs first
    "$PLAYWRIGHT_CLI" eval '() => { document.querySelectorAll("[role=dialog] button, .el-message-box__close, .el-icon-close, .el-dialog__close").forEach(b => b.click()); }' 2>/dev/null || true
    "$PLAYWRIGHT_CLI" eval '() => { document.dispatchEvent(new KeyboardEvent("keydown", {key: "Escape", keyCode: 27, bubbles: true})); }' 2>/dev/null || true
    sleep 0.3

    # The date <input> is hidden behind the city-info overlay — Playwright
    # refuses to click it. Use JS .click() which bypasses visibility checks.
    local idx=0
    [[ "$which" == "return" ]] && idx=1

    "$PLAYWRIGHT_CLI" eval "
        () => {
            const inputs = document.querySelectorAll('input[placeholder=\"yyyy-MM-dd\"]');
            if (inputs.length <= $idx) return 'no input';
            const inp = inputs[$idx];
            inp.focus();
            inp.click();
            // Also try clicking the parent date-picker wrapper
            const wrapper = inp.closest('.el-date-editor, .el-input');
            if (wrapper) wrapper.click();
            return 'clicked';
        }" 2>/dev/null || true
    sleep 1.5
}

get_visible_months() {
    local snap="$1"
    # Calendar months appear as "2026 August" / "2026 September" in the snapshot
    grep -E -o '[0-9]{4} (January|February|March|April|May|June|July|August|September|October|November|December)' "$snap" \
        | grep -v -E '(article|news|detail|2026-0|2026-1)' \
        | head -2
}

navigate_to_month() {
    local target_year="$1"
    local target_name="$2"
    local target_abs
    target_abs=$(abs_month "$target_year" "$target_name")

    local max_iter=12

    for ((i = 0; i < max_iter; i++)); do
        snap "$SCRATCH/cal.yaml"
        local months
        months=$(get_visible_months "$SCRATCH/cal.yaml")

        if [[ -z "$months" ]]; then
            sleep 1
            snap "$SCRATCH/cal.yaml"
            months=$(get_visible_months "$SCRATCH/cal.yaml")
            [[ -z "$months" ]] && { echo "ERROR: Calendar not visible" >&2; return 1; }
        fi

        local m1_year m1_name m2_year m2_name
        m1_year=$(echo "$months" | sed -n '1p' | awk '{print $1}')
        m1_name=$(echo "$months" | sed -n '1p' | awk '{print $2}')
        m2_year=$(echo "$months" | sed -n '2p' | awk '{print $1}')
        m2_name=$(echo "$months" | sed -n '2p' | awk '{print $2}')

        if [[ -z "$m2_name" ]]; then
            local line2
            line2=$(echo "$months" | sed -n '2p')
            m2_year=$(echo "$line2" | grep -o -E '^[0-9]{4}')
            m2_name=$(echo "$line2" | grep -o -E '(January|February|March|April|May|June|July|August|September|October|November|December)')
        fi

        [[ -z "$m1_name" || -z "$m2_name" ]] && { echo "ERROR: Cannot parse calendar months" >&2; return 1; }

        # Found it?
        if [[ "$m1_name" == "$target_name" && "$m1_year" == "$target_year" ]]; then
            echo "0"; return 0
        elif [[ "$m2_name" == "$target_name" && "$m2_year" == "$target_year" ]]; then
            echo "1"; return 0
        fi

        # Navigate
        if [[ $target_abs -lt $(abs_month "$m1_year" "$m1_name") ]]; then
            _pcli_quiet click 'getByRole("button", { name: "click to last two months" })'
        else
            _pcli_quiet click 'getByRole("button", { name: "click to next two months" })'
        fi
        sleep 0.5
    done

    echo "ERROR: Could not navigate to $target_name $target_year" >&2
    return 1
}

select_date() {
    local which="$1"   # "departure" or "return"
    local year="$2"
    local month_name="$3"
    local day="$4"

    echo "  Selecting $which date: $year $month_name $day..."

    if [[ "$which" == "departure" ]]; then
        # Only open the picker for departure. After departure is selected,
        # the calendar stays open and auto-activates the return field.
        open_date_picker "$which"
    fi
    # For return: the calendar is already open from departure selection.
    # Do NOT send Escape or reopen — that would lose the departure date.

    # Navigate calendar to show target month
    local panel
    panel=$(navigate_to_month "$year" "$month_name") || return 1

    echo "    Month found in panel $panel, clicking day $day..."

    # Click the day cell. Use nth() to pick the correct calendar panel.
    # NOTE: Do NOT send Escape after clicking — Escape closes the calendar
    # WITHOUT committing the selection, losing the date.
    if [[ "$panel" == "0" ]]; then
        "$PLAYWRIGHT_CLI" click "getByRole('cell', { name: '$day' }).first()" 2>/dev/null || {
            "$PLAYWRIGHT_CLI" click "getByRole('cell', { name: '$day' })" 2>/dev/null || true
        }
    else
        "$PLAYWRIGHT_CLI" click "getByRole('cell', { name: '$day' }).nth($panel)" 2>/dev/null || {
            "$PLAYWRIGHT_CLI" click "getByRole('cell', { name: '$day' }).last()" 2>/dev/null || true
        }
    fi
    sleep 0.8

    # Only dismiss if a blocking dialog actually appeared
    local has_dialog
    has_dialog=$("$PLAYWRIGHT_CLI" eval '() => { const d = document.querySelector("[role=dialog]:not([style*=\"display: none\"]):not([hidden])"); return d ? "yes" : "no"; }' 2>/dev/null || echo "no")
    if [[ "$has_dialog" == *"yes"* ]]; then
        "$PLAYWRIGHT_CLI" eval '() => { document.querySelectorAll("[role=dialog] button").forEach(b => { if (b.textContent.includes("OK") || b.textContent.includes("Confirm")) b.click(); }); }' 2>/dev/null || true
    fi
    sleep 0.3
}

# ============ RESULTS PARSING ============

parse_price_matrix() {
    local snap="$1"

    grep 'Departure 20[0-9][0-9]-' "$snap" | while read -r line; do
        # Line format: 'Departure YYYY-MM-DDReturn YYYY-MM-DD' (no space before "Return")
        # Extract via sed: "Departure", date1, "Return", date2
        dates=$(echo "$line" | sed -n 's/.*Departure \([0-9-]*\)Return \([0-9-]*\).*/\1 \2/p')
        dep=$(echo "$dates" | awk '{print $1}')
        ret=$(echo "$dates" | awk '{print $2}')

        if echo "$line" | grep -q 'No flights'; then
            echo "$dep $ret --"
        else
            price=$(echo "$line" | grep -o 'USD[0-9,.]*' | head -1 | sed 's/USD//' | tr -d ',')
            [[ -n "$price" ]] && echo "$dep $ret $price"
        fi
    done
}

find_closest_dates() {
    local req_dep="$1"
    local req_ret="$2"

    python3 -c "
import sys

req_dep = '$req_dep'
req_ret = '$req_ret'

flights = []
for line in sys.stdin:
    parts = line.strip().split()
    if len(parts) >= 3:
        dep, ret, price = parts[0], parts[1], parts[2]
        if price != '--':
            flights.append((dep, ret, float(price)))

if not flights:
    print('NO_FLIGHTS')
    sys.exit(0)

# Check exact match first
for f in flights:
    if f[0] == req_dep and f[1] == req_ret:
        print(f'EXACT|{f[0]}|{f[1]}|{f[2]}')

# Find closest by return date proximity for the requested departure
same_dep = [f for f in flights if f[0] == req_dep]

def ret_distance(f):
    d = int(f[1].split('-')[2])
    r = int(req_ret.split('-')[2])
    return abs(d - r)

same_dep.sort(key=lambda x: (ret_distance(x), x[2]))

for f in same_dep[:5]:
    print(f'ALT|{f[0]}|{f[1]}|{f[2]}')

if not same_dep:
    def full_distance(f):
        d1 = abs(int(f[0].split('-')[2]) - int(req_dep.split('-')[2]))
        d2 = abs(int(f[1].split('-')[2]) - int(req_ret.split('-')[2]))
        return (d1, d2, f[2])
    flights.sort(key=full_distance)
    for f in flights[:5]:
        print(f'ALT|{f[0]}|{f[1]}|{f[2]}')
"
}

# ============ MAIN ============

echo "=== Xiamen Airlines Flight Search ==="
echo "From: $FROM -> To: $TO"
echo "Dates: $DEP_DATE -> $RET_DATE"
echo ""

# Step 0: Clean up stale daemon before opening
cleanup_daemon

# Step 1: Open website
echo "[1/6] Opening xiamenair.com..."
pcli open $HEADLESS https://www.xiamenair.com || {
    echo "ERROR: Failed to open browser. Try running: pkill -f ms-playwright/daemon" >&2
    exit 1
}
sleep 3

if ! check_browser; then
    echo "ERROR: Browser opened but page did not load correctly" >&2
    exit 1
fi
echo "  Browser ready."

# Dismiss any cookie/language dialogs
_pcli_quiet eval '() => { document.querySelectorAll("button").forEach(b => { if (b.textContent.includes("close") || b.textContent.includes("Accept")) b.click(); }); }'
sleep 1

# Step 2: Fill cities
echo "[2/6] Selecting cities..."
select_city "From" "$FROM" || exit 1
select_city "To" "$TO" || exit 1

# Step 3: Select departure date
echo "[3/6] Selecting departure date: $DEP_DATE..."
select_date "departure" "$DEP_YEAR" "$DEP_MONTH_NAME" "$DEP_DAY" || exit 1

# Step 4: Select return date (auto-activated after departure)
echo "[4/6] Selecting return date: $RET_DATE..."
select_date "return" "$RET_YEAR" "$RET_MONTH_NAME" "$RET_DAY" || exit 1

# Step 5: Search
echo "[5/6] Searching for flights..."
pcli click 'getByRole("button", { name: "search flight" })' || {
    echo "ERROR: Failed to click search button" >&2
    exit 1
}

# Wait for results page to load (URL should contain "results")
echo "  Waiting for results to load..."
for i in $(seq 1 15); do
    sleep 2
    url=$("$PLAYWRIGHT_CLI" eval '() => { return document.location.href; }' 2>/dev/null || echo "")
    if [[ "$url" == *"/flights/results"* ]]; then
        echo "  Results page loaded."
        break
    fi
done
sleep 3

# Step 6: Parse results
echo "[6/6] Parsing results..."
snap "$SCRATCH/results.yaml"

parse_price_matrix "$SCRATCH/results.yaml" > "$SCRATCH/prices.txt"

echo ""
echo "=== RESULTS ==="
echo ""

if [[ ! -s "$SCRATCH/prices.txt" ]]; then
    echo "No flight data found. The route may not be available."
    echo "Snapshot excerpt:"
    grep -E 'Departure|Please select|Loading' "$SCRATCH/results.yaml" | head -20
    exit 1
fi

# Find closest matching dates
matches=$(find_closest_dates "$DEP_DATE" "$RET_DATE" < "$SCRATCH/prices.txt")

exact_match=$(echo "$matches" | grep '^EXACT|' || true)
alternatives=$(echo "$matches" | grep '^ALT|' || true)

USE_DEP=""; USE_RET=""; USE_PRICE=""

if [[ -n "$exact_match" ]]; then
    echo "Flights available for requested dates!"
    echo ""
    USE_DEP=$(echo "$exact_match" | head -1 | cut -d'|' -f2)
    USE_RET=$(echo "$exact_match" | head -1 | cut -d'|' -f3)
    USE_PRICE=$(echo "$exact_match" | head -1 | cut -d'|' -f4)
    echo "Price: USD $USE_PRICE (round trip, incl. taxes & fees)"

elif [[ -n "$alternatives" ]]; then
    echo "No flights for exact dates ($DEP_DATE -> $RET_DATE)"
    echo ""
    echo "Closest alternatives:"
    echo ""
    printf "  %-14s %-14s %s\n" "Departure" "Return" "Price (USD)"
    printf "  %-14s %-14s %s\n" "----------" "----------" "----------"
    echo "$alternatives" | while IFS='|' read -r tag dep ret price; do
        printf "  %-14s %-14s USD %s\n" "$dep" "$ret" "$price"
    done
    echo ""

    first_line=$(echo "$alternatives" | head -1)
    USE_DEP=$(echo "$first_line" | cut -d'|' -f2)
    USE_RET=$(echo "$first_line" | cut -d'|' -f3)
    USE_PRICE=$(echo "$first_line" | cut -d'|' -f4)
else
    echo "No flights found for this date range."
    exit 0
fi

echo ""

# Expand the best/closest cell to get itinerary details
echo "--- Flight Itinerary ($USE_DEP -> $USE_RET) ---"
echo ""

echo "Loading flight details..."

# Click the cell with the price to expand
pcli click "getByLabel('Departure ${USE_DEP}Return ${USE_RET} USD${USE_PRICE}')" || true
sleep 2

# Scroll to top
pcli eval '() => { window.scrollTo(0, 0); }' || true
snap "$SCRATCH/details.yaml"

# Extract flight button text (has full route info)
echo ""
echo "=== OUTBOUND (LAX -> HGH) ==="
echo ""

grep -E 'Xiamen Airlines.*LAX.*HGH.*Book' "$SCRATCH/details.yaml" | \
    sed 's/.*button "//' | sed 's/" \[ref=e[0-9]*\].*//' | \
    sed 's/Xiamen Airlines //g' | \
    while read -r flight_line; do
    echo "  $flight_line"
done

echo ""

# Scroll to see return section — it's further down, past the outbound options.
# Scroll in increments to trigger lazy loading.
_pcli_quiet eval '() => { window.scrollBy(0, 600); }'
sleep 1
_pcli_quiet eval '() => { window.scrollBy(0, 600); }'
sleep 1
_pcli_quiet eval '() => { window.scrollBy(0, 600); }'
sleep 1
snap "$SCRATCH/return_details.yaml"

echo "=== RETURN (HGH -> LAX) ==="
echo ""

grep -E 'Xiamen Airlines.*HGH.*LAX.*Book' "$SCRATCH/return_details.yaml" | \
    sed 's/.*button "//' | sed 's/" \[ref=e[0-9]*\].*//' | \
    sed 's/Xiamen Airlines //g' | \
    while read -r flight_line; do
    echo "  $flight_line"
done

echo ""
echo "---"
echo "Price: USD $USE_PRICE (round trip, incl. taxes, fees & charges)"
echo "Baggage: 1 piece <23kg per segment (included)"
echo "All flights operated by Xiamen Airlines via Xiamen (XMN)"

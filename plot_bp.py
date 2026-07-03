#!/usr/bin/env python3
import csv
import os

CSV_FILE = "blood_pressure_log.csv"

# ANSI color codes for terminal decoration
RED = "\033[91m"
BLUE = "\033[94m"
GREEN = "\033[92m"
YELLOW = "\033[93m"
RESET = "\033[0m"
BOLD = "\033[1m"
DIM = "\033[2m"

def load_data():
    if not os.path.exists(CSV_FILE):
        return []
    
    records = []
    with open(CSV_FILE, mode='r') as f:
        reader = csv.DictReader(f)
        for row in reader:
            if not row:
                continue
            try:
                # Expected: Datetime,Systolic,Diastolic,HeartRate,Arrhythmia
                dt = row.get("Datetime", "")
                systolic = int(row.get("Systolic", 0))
                diastolic = int(row.get("Diastolic", 0))
                heart_rate = int(row.get("HeartRate", 0))
                arr = row.get("Arrhythmia", "No")
                records.append({
                    "datetime": dt,
                    "systolic": systolic,
                    "diastolic": diastolic,
                    "heart_rate": heart_rate,
                    "arrhythmia": arr
                })
            except (ValueError, TypeError):
                continue
    return records

def get_bp_status(systolic, diastolic):
    # AHA Blood Pressure Categories
    if systolic > 180 or diastolic > 120:
        return "Hypertensive Crisis (Emergency!)", RED
    elif systolic >= 140 or diastolic >= 90:
        return "Hypertension Stage 2", RED
    elif (130 <= systolic <= 139) or (80 <= diastolic <= 89):
        return "Hypertension Stage 1", YELLOW
    elif (120 <= systolic < 130) and diastolic < 80:
        return "Elevated", YELLOW
    else:
        return "Normal", GREEN

def render_graph(records):
    if not records:
        print("❌ No blood pressure records found to plot.")
        return

    # To keep it readable in terminal, let's limit to last 20 readings
    max_cols = 15
    plot_records = records[-max_cols:]
    
    # Determine the Y axis bounds (min and max values across Sys, Dia, HR)
    all_values = []
    for r in plot_records:
        all_values.extend([r["systolic"], r["diastolic"], r["heart_rate"]])
    
    min_val = min(all_values)
    max_val = max(all_values)
    
    # Round min down to nearest 10, max up to nearest 10 with margin
    y_min = max(0, (min_val // 10) * 10 - 10)
    y_max = ((max_val // 10) + 1) * 10
    
    # Height of the graph in terminal rows
    height = 15
    y_range = y_max - y_min
    if y_range == 0:
        y_range = 10
        
    y_step = y_range / height

    # Prepare grid with threshold guide lines (80 mmHg and 120 mmHg)
    sys_thresh_row = int(round((120 - y_min) / y_step)) if y_min <= 120 <= y_max else -1
    dia_thresh_row = int(round((80 - y_min) / y_step)) if y_min <= 80 <= y_max else -1

    grid = []
    for r_idx in range(height + 1):
        if r_idx in (sys_thresh_row, dia_thresh_row):
            grid.append([f"{DIM}╌{RESET}" for _ in range(len(plot_records))])
        else:
            grid.append([" " for _ in range(len(plot_records))])

    # Draw values onto the grid
    # Systolic: 'S' (color coded), Diastolic: 'D' (color coded), Heart Rate: 'H' (Green)
    for col_idx, r in enumerate(plot_records):
        sys_row = int(round((r["systolic"] - y_min) / y_step))
        dia_row = int(round((r["diastolic"] - y_min) / y_step))
        hr_row = int(round((r["heart_rate"] - y_min) / y_step))
        
        # Clamp rows to valid grid range [0, height]
        sys_row = max(0, min(height, sys_row))
        dia_row = max(0, min(height, dia_row))
        hr_row = max(0, min(height, hr_row))
        
        # Determine colors based on individual thresholds
        sys_color = RED if r["systolic"] >= 140 else (YELLOW if r["systolic"] >= 120 else GREEN)
        dia_color = RED if r["diastolic"] >= 90 else (YELLOW if r["diastolic"] >= 80 else GREEN)

        # Draw vertical range connecting line between diastolic and systolic
        for r_idx in range(dia_row + 1, sys_row):
            grid[r_idx][col_idx] = f"{DIM}│{RESET}"
            
        # Draw Heart Rate
        grid[hr_row][col_idx] = f"{GREEN}H{RESET}"
        
        # Draw Diastolic and Systolic (overwriting HR if they overlap, for safety)
        grid[dia_row][col_idx] = f"{dia_color}D{RESET}"
        grid[sys_row][col_idx] = f"{sys_color}S{RESET}"

    # Print Header
    print(f"\n{BOLD}📊 BLOOD PRESSURE & HEART RATE GRAPH{RESET}")
    print(f"Legend: S = Systolic  │  D = Diastolic  │  H = Heart Rate (Green)")
    print(f"        {DIM}│ = Range (Systolic to Diastolic)  │  ╌ = Guide Line (80 / 120 mmHg){RESET}")
    print(f"Status: {GREEN}Green = Normal{RESET}  │  {YELLOW}Yellow = Elevated / Stage 1{RESET}  │  {RED}Red = Stage 2 / Crisis{RESET}\n")

    # Print the graph
    for row_idx in range(height, -1, -1):
        y_val = int(round(y_min + row_idx * y_step))
        # Print Y-axis label and vertical border
        print(f"{y_val:3d} ┤", end="")
        
        # Print row columns using 7-character width
        for col_idx in range(len(plot_records)):
            val = grid[row_idx][col_idx]
            print(f"   {val}   ", end="")
        print()

    # Print X-axis line (5 chars corner, followed by 7 dashes per column)
    print("    └" + "───────" * len(plot_records))

    # Print timestamps (just date or time depending on room)
    # Let's extract MM-DD and HH:MM
    dates = []
    times = []
    for r in plot_records:
        dt = r["datetime"]
        # Split "YYYY-MM-DD HH:MM:SS"
        try:
            parts = dt.split(" ")
            date_part = parts[0][5:] # MM-DD
            time_part = parts[1][:5] # HH:MM
        except IndexError:
            date_part = dt[-5:]
            time_part = "     "
        dates.append(date_part)
        times.append(time_part)

    # 5 spaces prefix, then each column date is " MM-DD " (7 characters)
    print("     ", end="")
    for d in dates:
        print(f" {d} ", end="")
    print()
    
    # 5 spaces prefix, then each column time is " HH:MM " (7 characters)
    print("     ", end="")
    for t in times:
        print(f" {t} ", end="")
    print("\n")

    # Print recent statistics
    latest = records[-1]
    status_text, color = get_bp_status(latest['systolic'], latest['diastolic'])
    print(f"{BOLD}Latest Reading ({latest['datetime']}):{RESET}")
    print(f"  BP:         {color}{latest['systolic']}/{latest['diastolic']}{RESET} mmHg ({color}{status_text}{RESET})")
    print(f"  Heart Rate: {BOLD}{latest['heart_rate']}{RESET} bpm")
    print(f"  Arrhythmia: {YELLOW if latest['arrhythmia'] == 'Yes' else RESET}{latest['arrhythmia']}{RESET}")
    print()

def main():
    records = load_data()
    render_graph(records)

if __name__ == "__main__":
    main()
